#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentPageLayoutTests {
    typealias JSON = ComponentJSON

    /// Two sources in one installation and an identically titled page in another.
    /// Only the explicitly opened comparison may read the second source.
    @MainActor final class Host {
        let area = Area(name: "Workshop", icon: .book, sortOrder: 0)
        let installation = UUID().uuidString
        let workspaceID = UUID().uuidString
        let other = UUID().uuidString
        var generation = UUID().uuidString
        var revision = 1
        var revisionChecks = 0
        var removed = false
        var pages = [String]()
        var reads = [String]()
        let title: String
        let source: String

        init(title: String = "Calendar", source: String = "Calendar 3") {
            self.title = title
            self.source = source
        }

        func catalog() -> JSON {
            let scope = area.id.uuidString
            let operation: JSON = .object([
                "id": .string("list"), "availability": .array([.string("view")]), "effects": .array([.string("read")]),
                "execution": .object(["adapter": .string("storage"), "action": .string("list"),
                                      "collection": .string("events"), "slot": .string("calendar")])
            ])
            let connector: JSON = .object(["operations": .array([operation])])
            let packages: [JSON] = [installation, other].map { id in
                .object(["id": .string(id), "generation": .string(generation),
                         "memberAreas": .array([.string(scope)]),
                         "manifest": .object(["id": .string("calendar"), "name": .string(title)]),
                         "connectors": .object(["calendar": connector])])
            }
            var bindings = [JSON]()
            for id in ["one", "two", "foreign", "plain"] where !removed || id != "one" {
                let package = id == "foreign" ? other : installation
                let base: JSON = .object(["area": .string(scope), "installation": .string(package),
                    "enabled": .bool(true), "version": .number(3), "entry": .string("calendar")])
                let view = base.updating("kind", .string("view")).updating("id", .string(id))
                if id == "plain" {
                    bindings.append(view.updating("entry", .string("reading")).updating("name", .string("Reading")))
                } else {
                    let link = "link-" + id
                    bindings.append(base.updating("kind", .string("connector")).updating("id", .string(link))
                        .updating("name", .string(id == "one" ? source : id == "two" ? "Studio" : "Other"))
                        .updating("operations", .array([.string("list")])))
                    bindings.append(view.updating("name", .string(id == "two" ? "Studio" : title))
                        .updating("connector", .string(link)).updating("connectorVersion", .number(3)))
                }
            }
            return .object(["workspaceID": .string(workspaceID), "revision": .number(Double(revision)), "memberships": .bool(true),
                "areaEnabled": .bool(true), "componentsAlwaysOn": .number(1),
                "installations": .array(packages), "bindings": .array(bindings)])
        }

        func respond(_ request: ComponentClient.Payload) throws -> JSON {
            let id = request["binding"]?.stringValue ?? ""
            switch request["action"] {
            case .string("catalog"): return catalog()
            case .string("revision"):
                revisionChecks += 1
                return .object(["revision": .number(Double(revision))])
            case .string("page"):
                pages.append(id)
                let source: JSON = .object(["id": .string("rows"), "operation": .string("list"), "input": .object([:])])
                let list: JSON = .object(["type": .string("list"), "source": .string("rows"),
                    "fields": .array([.string("title"), .string("date")])])
                let calendar: JSON = .object(["type": .string("calendar"), "source": .string("rows"),
                                              "accessibility": .string(title)])
                return .object(["page": .object(["title": .string(id == "plain" ? "Reading" : title),
                    "dataSources": .array([source]), "layout": .array(id == "plain" ? [list] : [calendar, list])])])
            case .string("invoke"):
                try #require(request["readOnly"] == .bool(true) && request["operation"] == .string("list"))
                try #require(request["area"] == .string(area.id.uuidString))
                reads.append(id)
                let items: [JSON] = (1...24).map { index in
                    .object(["id": .string("event-\(index)"), "version": .number(1),
                             "title": .string("Workshop \(index)"), "date": .string("2027-01-02")])
                }
                return .object(["status": .string("ok"), "data": .object(["items": .array(items),
                    "total": .number(Double(items.count)), "revision": .number(1)])])
            default:
                Issue.record("Unexpected request \(String(describing: request["action"]))")
                throw ServerError.invalidResponse
            }
        }
    }

    @Test func sourceAndManagementAreBoundToTheDisplayedInstallation() async throws {
        let host = Host()
        let client = ComponentClient(area: host.area.id) { try host.respond($0) }
        defer { client.invalidate() }
        await client.refresh(force: true)
        let first = try #require(client.pages("view").first { $0.fieldID == "one" })
        let target = try #require(client.destinations().first { $0.id == "one" })
        let choices = AgendaSource.candidates(client, from: first)
        #expect(choices.map(\.id) == ["one", "two"])
        #expect(target.installation?.id == host.installation)
        #expect(target.matches(client, in: host.area.id))
        #expect(!target.matches(client, in: UUID()))
        #expect(host.pages.isEmpty && host.reads.isEmpty)
        host.generation = UUID().uuidString
        host.revision += 1
        await client.refresh(force: true)
        #expect(!target.matches(client, in: host.area.id))
        host.removed = true
        host.revision += 1
        await client.refresh(force: true)
        #expect(!target.matches(client, in: host.area.id))
        #expect(choices.first?.current(in: client) == false)
        #expect(host.pages.isEmpty && host.reads.isEmpty)
    }

    @MainActor @Observable fileprivate final class Navigation {
        var page: WorkspacePage? = .component("one")
        var managed = [AreaDestination]()
    }

    private struct Scene: View {
        let workspace: Workspace
        let host: Host
        let session: AreaSession
        let navigation: Navigation
        var body: some View {
            AreaDashboard(workspace: workspace, area: host.area, session: session, selection: navigation.page,
                show: { navigation.page = $0 }, openSettings: { Issue.record("Wrong settings target") },
                managePage: { navigation.managed.append($0) })
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_COMPONENT_PAGE_OUTPUT"] != nil))
    func selectedPageRemainsStationaryAroundAScrollingCalendar() async throws {
        let env = ProcessInfo.processInfo.environment
        let output = try #require(env["AIDES_COMPONENT_PAGE_OUTPUT"])
        let home = try #require(env["HOME"])
        try #require(!CloudPreviewData.isPreview && home == env["CFFIXED_USER_HOME"])
        let base = URL(fileURLWithPath: home).resolvingSymlinksInPath().path
        let root = URL(fileURLWithPath: "/private/tmp").resolvingSymlinksInPath().path
        try #require(home.hasPrefix("/private/tmp/") && base.hasPrefix(root + "/"))
        try #require(URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().path == base)
        let folder = URL(fileURLWithPath: output, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        _ = NSApplication.shared
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows) != .success {
            NSApp.finishLaunching()
        }
        let system = UserDefaults.standard
        let key = UserDefaults.argumentDomain
        let previous = system.volatileDomain(forName: key)
        defer {
            system.removeVolatileDomain(forName: key)
            system.setVolatileDomain(previous, forName: key)
        }
        for language in AppLanguage.allCases.filter({ $0 != .english }) + [.english] {
            var domain = previous
            domain["aides.language"] = language.rawValue
            system.removeVolatileDomain(forName: key)
            system.setVolatileDomain(domain, forName: key)
            let suite = "Aides.ComponentPage." + UUID().uuidString
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let localization = DesktopLocalization(preferences: defaults)
            localization.language = language
            try await DesktopLocalization.$shared.withValue(localization) {
                for narrow in [true, false] {
                    defaults.set(narrow ? "dark" : "light", forKey: "aides.appearance")
                    defaults.set(narrow ? 20 : 13, forKey: DesktopTypography.uiKey)
                    let suffix = language.rawValue + (narrow ? "-390" : "-1040")
                    try await exercise(folder.appending(path: suffix), defaults, language, narrow: narrow)
                    if language == .english || language == .simplifiedChinese {
                        try await sourcePanels(folder.appending(path: suffix), defaults: defaults, narrow: narrow)
                    }
                }
            }
        }
    }
    private func exercise(_ path: URL, _ defaults: UserDefaults, _ language: AppLanguage, narrow: Bool) async throws {
        let labels = ["en": "Calendar", "zh-Hans": "日历", "zh-Hant": "日曆", "ar": "التقويم",
                      "es": "Calendario", "fr": "Calendrier", "ja": "カレンダー"]
        let name = labels[language.rawValue] ?? "Calendar"
        let host = Host(title: name, source: narrow ? String(repeating: name + " ", count: 6) + "B432" : name + " 3")
        let workspace = Workspace(preview: true)
        workspace.deviceID = UUID()
        workspace.state.areas = [host.area]
        let client = ComponentClient(area: host.area.id) { try host.respond($0) }
        await client.refresh(force: true)
        let session = try #require(AreaSession(preview: workspace, client: client))
        defer { session.invalidate() }
        let navigation = Navigation()
        let size = CGSize(width: narrow ? 390 : 1040, height: 684)
        let scene = Scene(workspace: workspace, host: host, session: session, navigation: navigation)
            .frame(width: size.width, height: size.height)
            .environment(\.appearsActive, true)
            .desktopWindowStyle().defaultAppStorage(defaults)
        let view = NSHostingView(rootView: scene)
        let window = NSWindow(contentRect: .init(origin: .zero, size: size), styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.contentView = view
        window.setContentSize(size)
        window.center()
        window.orderBack(nil)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.makeFirstResponder(nil)
            window.close()
        }
        func settle(_ duration: Int = 220) async throws {
            try await Task.sleep(for: .milliseconds(duration))
            view.layoutSubtreeIfNeeded()
        }
        func capture(_ state: String) throws {
            let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: image)
            let data = try #require(image.representation(using: .png, properties: [:]))
            let file = URL(fileURLWithPath: path.path + "-" + state + ".png")
            try data.write(to: file, options: .withoutOverwriting)
            print(file.lastPathComponent, "pages", host.pages, "reads", host.reads)
        }
        func element(_ id: String) throws -> AnyObject {
            let matches = nodes(window).filter { $0.accessibilityIdentifier?() == id }
            if matches.count != 1 {
                print("missing/duplicate", id, nodes(window).compactMap { $0.accessibilityIdentifier?() })
            }
            try #require(matches.count == 1, "\(id)")
            return matches[0]
        }
        func frame(_ id: String) throws -> CGRect {
            let node = try element(id)
            let rect = try #require(node.accessibilityFrame?())
            return view.convert(window.convertFromScreen(rect), from: nil)
        }
        func press(_ id: String) throws {
            let node = try element(id)
            try #require(node.accessibilityPerformPress?() == true, "\(id)")
        }
        try await settle(400)
        try capture("top")
        try #require(host.pages == ["one"] && host.reads == ["one"])
        let controls = ["agenda-picker", "agenda-all-sources", "agenda-connect", "component-page-manage-one"]
        let ids = ["workspace-page-title", "component-source-one", "component-reload-one"] + controls
        let frames = try ids.map(frame)
        let title = frames[0]
        let leading = language.layoutDirection == .rightToLeft ? size.width - title.maxX : title.minX
        print("frames", path.lastPathComponent, frames)
        #expect(abs(leading - 20) < 3 && abs(title.midY - 25) < 3 && title.width > 0)
        for action in frames[1...2] { #expect(abs(action.midY - 25) < 3) }
        var used = [CGRect]()
        let footer = try frame("component-footer")
        for rect in frames[3...] {
            #expect(rect.width > 0 && rect.height > 0 && footer.insetBy(dx: -2, dy: -2).contains(rect))
            #expect(!used.contains { $0.intersects(rect.insetBy(dx: 1, dy: 1)) })
            #expect(view.bounds.insetBy(dx: -1, dy: -1).contains(rect))
            used.append(rect)
        }
        let scroller = try #require(child(NSScrollView.self, in: view))
        let clip = scroller.contentView
        let visible = view.convert(clip.bounds, from: clip)
        #expect(visible.minY >= 49 && visible.maxY <= footer.minY)
        let document = try #require(scroller.documentView)
        try #require(document.bounds.height > visible.height)
        let start = clip.bounds.origin.y
        clip.scroll(to: .init(x: 0, y: document.bounds.maxY - clip.bounds.height))
        scroller.reflectScrolledClipView(clip)
        try await settle()
        try capture("bottom")
        #expect(clip.bounds.origin.y > start)
        let after = try ids.map(frame)
        #expect(frames == after)
        #expect(host.pages == ["one"] && host.reads == ["one"])
        guard !narrow && language == .english else { return }

        try press("component-page-manage-one")
        try await settle()
        try #require(navigation.managed.count == 1)
        let managed = navigation.managed[0]
        #expect(managed.id == "one" && managed.installation?.id == host.installation)
        try press("component-reload-one")
        try await settle()
        #expect(host.reads == ["one", "one"])
        try press("agenda-all-sources")
        try await settle(580)
        let sheet = try #require(window.attachedSheet)
        #expect(host.reads.sorted() == ["one", "one", "one", "two"])
        let done = try #require(nodes(sheet).first {
            $0.accessibilityRole?() == .button && ($0.accessibilityLabel?() == L10n.text("Done") ||
                                                   $0.accessibilityTitle?() == L10n.text("Done"))
        })
        try #require(done.accessibilityPerformPress?() == true)
        try await settle(520)
        try #require(window.attachedSheet == nil)
        let picker = try #require(child(DesktopPickerTrigger.self, in: view, matching: {
            $0.accessibilityIdentifier() == "agenda-picker"
        }))
        try #require(picker.accessibilityPerformShowMenu())
        let popup = try #require(window.childWindows?.compactMap { $0 as? DesktopPickerPanel }.first)
        print("source menu", popup.frame, "initial", popup.highlightedID as Any)
        try #require(popup.highlightedID == AnyHashable("one"))
        for (key, chars) in [(125, "\u{F701}"), (36, "\r")] {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: UInt16(key)))
            NSApplication.shared.sendEvent(event)
            print("key", key, "highlight", popup.highlightedID as Any, "visible", popup.confirmationID as Any,
                  "expanded", picker.isAccessibilityExpanded(), "destination", navigation.page as Any)
            if key == 125 { try #require(popup.confirmationID == AnyHashable("two")) }
        }
        try await settle(380)
        try capture("switched")
        try #require(navigation.page == .component("two"))
        #expect(host.reads.count == 5 && host.reads.last == "two")
        try press("component-page-manage-two")
        #expect(navigation.managed.last?.id == "two")
        navigation.page = .component("plain")
        try await settle(350)
        try capture("plain")
        #expect(!nodes(window).contains { $0.accessibilityIdentifier?() == "agenda-picker" })
        try press("component-page-manage-plain")
        #expect(navigation.managed.last?.id == "plain")
        navigation.page = .component("foreign")
        try await settle(350)
        try press("component-page-manage-foreign")
        #expect(navigation.managed.last?.installation?.id == host.other)
        navigation.page = .component("one")
        try await settle(350)
        workspace.isConnected = false
        try await settle()
        #expect(!nodes(window).contains { $0.accessibilityIdentifier?() == "agenda-picker" })
        workspace.isConnected = true
        try await settle()
        let previousChecks = host.revisionChecks
        let beforeSetup = host.reads
        try press("agenda-connect")
        try await settle(600)
        let settings = try #require(window.attachedSheet)
        #expect(!nodes(settings).contains { $0.accessibilityIdentifier?() == "agenda-reload-all" })
        window.endSheet(settings)
        try await settle(520)
        #expect(host.revisionChecks == previousChecks + 1 && host.reads == beforeSetup)
        host.removed = true
        host.revision += 1
        await client.refresh(force: true)
        try await settle()
        try capture("removed")
        #expect(!nodes(window).contains { controls.contains($0.accessibilityIdentifier?() ?? "") })
        #expect(!managed.matches(client, in: host.area.id))
    }

    private func sourcePanels(_ path: URL, defaults: UserDefaults, narrow: Bool) async throws {
        let f = GroupH04uiTests.Fixture(narrow ? "telegram" : "discord")
        defer { f.client.invalidate() }
        let other = f.binding.updating("id", .string("view2")).updating("name", .string("Cedar"))
        f.additionalPages = [other, other.updating("id", .string("view3")).updating("installation", .string("other"))]
        let live = try await f.open()
        defer { live.close() }
        let installation = ContextInstallation(id: f.install.stringValue ?? "", generation: f.generation.stringValue ?? "")
        let page = AreaDestination(id: "view", title: "Channels", qualifier: nil, source: "Channels",
                                   installation: installation, epoch: f.client.epoch)
        let workspace = Workspace(preview: true)
        workspace.state.areas = [Area(id: f.area, name: "Workshop", icon: .book, sortOrder: 0)]
        let navigation = Navigation()
        let management = WorkspaceManageFeaturesButton(page: page) { navigation.managed.append($0) }
        let controls = ComponentPageSourceActions(open: { navigation.page = .component($0) }, manage: management)
        let surface = BotChannelSurface(workspace: workspace, client: f.client, binding: f.binding, alias: page.name,
            show: { _ in Issue.record("Unexpected embedded action") }, sourceActions: controls,
            online: true, failed: false, session: live, retry: { Issue.record("Unexpected retry") })
        let accounts = [InboxAccount(binding: f.binding, account: "a", label: "Office", operations: []),
                        InboxAccount(binding: other, account: "b", label: "Studio", operations: [])]
        let mail = InboxGroup(title: "Mail", accounts: accounts) { account in
            ComponentPageSurface(title: account.label) { EmptyView() } content: {
                Text(account.label).accessibilityIdentifier("account-" + account.id)
            }
        } management: { management }
        let size = CGSize(width: narrow ? 390 : 1040, height: 684)
        let window = NSWindow(contentRect: .init(origin: .zero, size: size), styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.center()
        defer { window.close() }

        func mount<V: View>(_ view: V) async throws -> NSView {
            let host = NSHostingView(rootView: view.environment(\.componentPagePlacement, .workspace)
                .frame(width: size.width, height: size.height).desktopWindowStyle().defaultAppStorage(defaults))
            window.contentView = host
            window.setContentSize(size)
            window.orderBack(nil)
            try await Task.sleep(for: .milliseconds(300))
            host.layoutSubtreeIfNeeded()
            return host
        }
        func item(_ id: String) throws -> AnyObject {
            let matches = nodes(window).filter { $0.accessibilityIdentifier?() == id }
            try #require(matches.count == 1, "\(id)")
            return matches[0]
        }
        func capture(_ tag: String, controls: [String]) throws {
            let view = try #require(window.contentView)
            let footer = try #require(try item("component-footer").accessibilityFrame?())
            for id in controls + ["component-page-manage-view"] {
                let rect = try #require(try item(id).accessibilityFrame?())
                #expect(footer.insetBy(dx: -2, dy: -2).contains(rect))
            }
            let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: image)
            let bytes = try #require(image.representation(using: .png, properties: [:]))
            try bytes.write(to: URL(fileURLWithPath: path.path + "-" + tag + ".png"), options: .withoutOverwriting)
        }
        _ = try await mount(mail)
        try capture("mail", controls: ["component-inboxes", "component-inboxes-together"])
        try #require(try item("component-inboxes-together").accessibilityPerformPress?() == true)
        try await Task.sleep(for: .milliseconds(200))
        _ = try item("account-view2")
        try capture("mail-together", controls: ["component-inboxes"])
        let view = try await mount(surface)
        try capture("channels", controls: ["bot-source-picker"])
        let picker = try #require(child(DesktopPickerTrigger.self, in: view, matching: {
            $0.accessibilityIdentifier() == "bot-source-picker"
        }))
        try #require(picker.accessibilityPerformShowMenu())
        let popup = try #require(window.childWindows?.compactMap { $0 as? DesktopPickerPanel }.first)
        try #require(popup.highlightedID == AnyHashable("view"))
        try #require(window.firstResponder === picker && picker.isAccessibilityExpanded())
        let displayed = try #require(picker.accessibilityValue() as? String)
        #expect(!displayed.contains(where: \.isNewline) && displayed.contains("account"))
        #expect(picker.bounds.height <= 42)
        let original = f.client.pagePresentation(f.binding).label
        let tip = try #require(picker.toolTip)
        for line in original.split(whereSeparator: \.isNewline).map(String.init) {
            #expect(tip.localizedCaseInsensitiveContains(line))
            #expect(displayed.localizedCaseInsensitiveContains(line) ||
                    picker.accessibilityHelp()?.localizedCaseInsensitiveContains(line) == true)
        }
        let menu = try #require(popup.contentView)
        menu.layoutSubtreeIfNeeded()
        let sheet = try #require(menu.bitmapImageRepForCachingDisplay(in: menu.bounds))
        menu.cacheDisplay(in: menu.bounds, to: sheet)
        let bytes = try #require(sheet.representation(using: .png, properties: [:]))
        try bytes.write(to: URL(fileURLWithPath: path.path + "-channels-open.png"), options: .withoutOverwriting)

        for (key, chars) in [(125, "\u{F701}"), (36, "\r")] {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: UInt16(key)))
            NSApplication.shared.sendEvent(event)
        }
        try #require(navigation.page == .component("view2"))
        #expect(!picker.isAccessibilityExpanded() && window.firstResponder === picker)
        #expect(f.log.isEmpty)
        live.close()
        try await Task.sleep(for: .milliseconds(200))
        #expect(!nodes(window).contains { $0.accessibilityIdentifier?() == "bot-source-picker" })
    }

    private func child<T: NSView>(_ type: T.Type, in view: NSView, matching: (T) -> Bool = { _ in true }) -> T? {
        if let match = view as? T, matching(match) { return match }
        for item in view.subviews {
            if let match = child(type, in: item, matching: matching) { return match }
        }
        return nil
    }

    private func nodes(_ window: NSWindow) -> [AnyObject] {
        guard let view = window.contentView else { return [] }
        var windows: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows)
        _ = view.accessibilityHitTest(window.convertPoint(toScreen: .init(x: 22, y: 30)))
        var pending = [view as AnyObject]
        var seen = Set<ObjectIdentifier>()
        var result = [AnyObject]()
        while let node = pending.popLast(), seen.count < 2048 {
            guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
            result.append(node)
            pending += (node.accessibilityChildren?() ?? []).map { $0 as AnyObject }
        }
        return result
    }
}
#endif
