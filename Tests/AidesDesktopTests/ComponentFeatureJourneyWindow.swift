#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// In-process AppKit controls only. No system input events, display capture,
/// real workspace, authenticated calls or changes to the user's preferences.
@MainActor private final class FeatureJourneyWindow {
    let window: NSWindow
    let host: NSView
    let folder: URL
    let scale: Int
    let names = ["connector", "skill", "view", "widget"]

    init(_ peer: FeatureJourneyPeer, client: ComponentClient, folder: URL,
         dark: Bool, scale: Int, preferences: UserDefaults, width: CGFloat? = nil, ui: Int? = nil,
         surface: AnyView? = nil) throws {
        self.folder = folder
        self.scale = scale
        let target = try peer.target()
        let content: AnyView
        if let surface {
            content = surface
        } else if peer.scenario == .pending {
            // Inject service-side approval separately from the selected values.
            let services = ComponentCapabilityServices(["youtubepublic": .approval, "youtube": .approval])
            content = AnyView(Form {
                VStack(alignment: .leading, spacing: 14) {
                    ComponentActivationSection(workspace: peer.workspace, client: client, item: peer.item,
                        target: target, open: nil, services: services, pending: [])
                }
            }.formStyle(.desktopSettings).componentSettingsStyle())
        } else {
            content = AnyView(ComponentSettings(workspace: peer.workspace, setup: target,
                                                client: client, requireMember: true))
        }
        let tall = peer.scenario == .pending
        let bounds = NSRect(x: 0, y: 0, width: width ?? (dark ? 510 : 880), height: tall ? 1580 : 1160)
        let typography = DesktopTypography(ui: ui ?? (dark ? 16 : 15))
        let root = content
            .frame(width: bounds.width, height: bounds.height)
            .background(Color(nsColor: .windowBackgroundColor))
            .desktopColors()
            .defaultAppStorage(preferences)
            .font(typography.uiFont(.body))
            .environment(\.desktopTypography, typography)
            .environment(\.appearsActive, true)
            .environment(\.displayScale, CGFloat(scale))
            .environment(\.locale, L10n.locale)
            .environment(\.colorScheme, dark ? .dark : .light)
        host = NSHostingView(rootView: root)
        window = NSWindow(contentRect: bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.contentView = host
        window.orderBack(nil)
        window.setContentSize(bounds.size)
    }

    func controls<T: NSView>(_ type: T.Type) -> [T] {
        func collect(_ view: NSView) -> [T] {
            if let control = view as? T { return [control] }
            return view.subviews.flatMap { collect($0) }
        }
        return collect(host).filter { !$0.isHiddenOrHasHiddenAncestor }.sorted {
            $0.convert($0.bounds, to: nil).midY > $1.convert($1.bounds, to: nil).midY
        }
    }

    var switches: [NSSwitch] { controls(NSSwitch.self) }
    var search: NSTextField? { controls(NSTextField.self).first { $0.isEditable } }

    var nodes: [AnyObject] {
        host.layoutSubtreeIfNeeded()
        var windows: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows)
        _ = host.accessibilityHitTest(window.convertPoint(toScreen: .init(x: 20, y: 20)))
        var result = [AnyObject]()
        var stack = [host as AnyObject]
        var seen = Set<ObjectIdentifier>()
        while let node = stack.popLast(), seen.count < 1200 {
            guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
            result.append(node)
            stack += (node.accessibilityChildren?() ?? []).map { $0 as AnyObject }
        }
        return result
    }

    var labels: [String] {
        nodes.flatMap { node in
            [node.accessibilityLabel?(), node.accessibilityTitle?(), node.accessibilityHelp?(),
             (node.accessibilityValue?() as Any?) as? String].compactMap { $0 }
        }
    }

    var switchIDs: [String] {
        nodes.filter { $0.accessibilityRole?() == .checkBox }.sorted {
            ($0.accessibilityFrame?().midY ?? 0) > ($1.accessibilityFrame?().midY ?? 0)
        }.compactMap { $0.accessibilityIdentifier?() }
    }

    var groups: [String] {
        let prefix = "activation-group-"
        return nodes.compactMap { node -> (String, CGFloat)? in
            guard let id = node.accessibilityIdentifier?(), id.hasPrefix(prefix),
                  let frame = node.accessibilityFrame?(), !frame.isEmpty else { return nil }
            return (String(id.dropFirst(prefix.count)), frame.midY)
        }.sorted { $0.1 > $1.1 }.map(\.0)
    }

    var save: AnyObject? {
        nodes.first { $0.accessibilityIdentifier?() == "activation-confirm" && $0.isAccessibilityEnabled?() != false }
    }

    func wait(_ stage: String, until condition: () -> Bool) async throws {
        let stop = ContinuousClock.now.advanced(by: .seconds(5))
        repeat {
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
            if condition() { return }
        } while ContinuousClock.now < stop
        try capture("failed-" + stage)
        Issue.record("Stalled at \(stage), groups \(groups), switches \(switches.count), labels \(labels)")
        throw ServerError.invalidResponse
    }

    func capture(_ name: String) throws {
        host.layoutSubtreeIfNeeded()
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let bytes = try #require(rep.representation(using: .png, properties: [:]))
        // Backing pixels are the actual test Mac's, displayScale is injected.
        let suffix = "-layout\(scale)x-backing\(Int(window.backingScaleFactor))x.png"
        try bytes.write(to: folder.appending(path: name + suffix))
    }

    func node(_ id: String) -> AnyObject? {
        nodes.first { $0.accessibilityIdentifier?() == id }
    }

    func press(_ id: String, at location: Testing.SourceLocation = #_sourceLocation) throws {
        let item = try #require(node(id), "Missing \(id)", sourceLocation: location)
        try #require(item.accessibilityPerformPress?() == true, "Could not press \(id)", sourceLocation: location)
    }

    func filter(_ text: String, count: Int, groups expected: [String]) async throws {
        let field = try #require(search)
        try #require(window.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        try await wait("filter-\(text)") { self.switches.count == count && self.groups == expected }
        #expect(field.stringValue == text)
    }

    func clear(count: Int) async throws {
        let label = L10n.text("Clear search")
        let clear = try #require(nodes.first { $0.accessibilityLabel?() == label || $0.accessibilityTitle?() == label })
        try #require(clear.accessibilityPerformPress?() == true)
        try await wait("clear") { self.search?.stringValue == "" && self.switches.count == count && self.groups == self.names }
    }

    func verifyLayout() throws {
        let titles = [ccText("Connectors", "连接器"), ccText("Skills", "技能"),
                      ccText("Views", "视图"), ccText("Widgets", "小组件")]
        let texts = labels
        for title in titles { #expect(texts.contains(title)) }
        #expect(groups == names)
        for removed in ["Features", "功能", "Pause in this Area…", "Remove from Coding…", "在此领域暂停…", "从 Coding 移除…"] {
            #expect(!texts.contains(removed))
        }
        let field = try #require(search)
        let frame = field.convert(field.bounds, to: nil)
        let bounds = host.convert(host.bounds, to: nil)
        #expect(bounds.maxY - frame.maxY < 55)
        #expect(frame.width > bounds.width * 0.7)
        let first = try #require(switches.first)
        #expect(first.convert(first.bounds, to: nil).maxY < frame.minY)
        #expect(field.isEnabled)
        for pair in zip(switches, switches.dropFirst()) {
            let upper = pair.0.convert(pair.0.bounds, to: nil)
            let lower = pair.1.convert(pair.1.bounds, to: nil)
            #expect(upper.minY > lower.maxY)
            #expect(abs(upper.maxX - lower.maxX) < 2)
        }
    }
}

extension ComponentFeatureJourneyTests {
    private func exercise(_ action: @MainActor (URL, UserDefaults, Bool) async throws -> Void) async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_FEATURE_JOURNEY_DIR"])
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let prefsName = "Aides.feature.journey." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: prefsName))
        defer { preferences.removePersistentDomain(forName: prefsName) }
        let localization = DesktopLocalization(preferences: preferences)
        let app = NSApplication.shared
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows) != .success {
            app.finishLaunching()
        }
        // SwiftUI can update a hosted view on AppKit's run loop without
        // inheriting the test's task locals. Override just this process's
        // volatile domain and restore it even if a window assertion throws.
        let domain = UserDefaults.argumentDomain
        let original = UserDefaults.standard.volatileDomain(forName: domain)
        defer {
            UserDefaults.standard.removeVolatileDomain(forName: domain)
            UserDefaults.standard.setVolatileDomain(original, forName: domain)
        }
        try await DesktopLocalization.$shared.withValue(localization) {
            for dark in [false, true] {
                localization.language = dark ? .simplifiedChinese : .english
                var arguments = original
                arguments["aides.language"] = dark ? "zh-Hans" : "en"
                UserDefaults.standard.removeVolatileDomain(forName: domain)
                UserDefaults.standard.setVolatileDomain(arguments, forName: domain)
                try #require(DesktopLocalization.shared.language == (dark ? .simplifiedChinese : .english))
                try #require(UserDefaults.standard.string(forKey: "aides.language") == (dark ? "zh-Hans" : "en"))
                try await action(folder, preferences, dark)
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_FEATURE_JOURNEY_DIR"] != nil))
    func searchEditAnotherFeatureSaveAndReopen() async throws {
        try await exercise { folder, prefs, dark in
            for path in ["connector", "connectors"] {
                let peer = try FeatureJourneyPeer(folder: path)
                let client = await peer.client()
                let before = peer.bindings
                let scale = path == "connector" ? 1 : 2
                let suffix = path + (dark ? "-zh-dark" : "-en-light")
                let surface = try FeatureJourneyWindow(peer, client: client, folder: folder, dark: dark,
                                                       scale: scale, preferences: prefs)
                defer { surface.window.close() }
                try await surface.wait("settings") { surface.switches.count == 9 && surface.groups == surface.names }
                try surface.capture("settings-" + suffix)
                try surface.verifyLayout()
                #expect(surface.search?.currentEditor() == nil)
                try await surface.filter("no_such_feature", count: 0, groups: [])
                #expect(surface.labels.contains(ccText("No matching features", "没有匹配的功能")))
                try await surface.clear(count: 9)
                try await surface.filter(ccText("Recent uploads", "最近上传"), count: 2, groups: ["view", "widget"])
                try await surface.filter(ccText("Browse my subscriptions", "浏览我的订阅"), count: 1, groups: ["connector"])
                #expect(surface.labels.contains(ccText("YouTube channel", "YouTube 频道")))
                try surface.capture("operation-" + suffix)
                let operation = try #require(surface.switches.first)
                try #require(operation.isEnabled && operation.state == .on)
                _ = operation.accessibilityPerformPress()
                try await surface.wait("operation-review") {
                    peer.previews.last?["intent"]?["operations"]?["youtube"] == .array([.string("playlists"), .string("uploads")]) &&
                    surface.save != nil
                }
                try await surface.filter(ccText("Plan a YouTube playlist", "规划 YouTube 播放列表"), count: 1, groups: ["skill"])
                let skill = try #require(surface.switches.first)
                try #require(skill.isEnabled && skill.state == .on)
                _ = skill.accessibilityPerformPress()
                try await surface.wait("skill-review") {
                    peer.previews.last?["intent"]?["enabled"]?["skill:youtube"] == .bool(false) && surface.save != nil
                }
                try await surface.clear(count: 9)
                #expect(surface.switches.map(\.state) == [.on, .off, .on, .on, .off, .on, .on, .on, .on])
                try await surface.filter(ccText("Search videos", "搜索视频"), count: 1, groups: ["view"])
                try surface.capture("review-" + suffix)
                #expect(peer.writes.isEmpty)
                let save = try #require(surface.save)
                try #require(save.accessibilityPerformPress?() == true)
                try await surface.wait("saved") {
                    client.revision == 5 && surface.labels.contains(ccText("Choices saved in this Area", "已在此领域保存选择"))
                }
                #expect(peer.writes.count == 1)
                #expect(peer.bindings.count == before.count)
                let changed = zip(peer.bindings, before).filter { $0 != $1 }.map { $0.0.activationKey }
                #expect(changed == ["connector:youtube", "skill:youtube"])
                let fresh = await peer.client()
                #expect(fresh.bindings == client.bindings)
                let reopened = try FeatureJourneyWindow(peer, client: fresh, folder: folder, dark: dark,
                                                       scale: scale, preferences: prefs)
                defer { reopened.window.close() }
                try await reopened.wait("reopened") { reopened.switches.count == 9 && reopened.groups == reopened.names }
                #expect(reopened.switches.map(\.state) == [.on, .off, .on, .on, .off, .on, .on, .on, .on])
                #expect(reopened.save == nil)
                try reopened.capture("reopened-" + suffix)
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_FEATURE_JOURNEY_DIR"] != nil))
    func oneSkillEmptyOfflineAndRestricted() async throws {
        try await exercise { folder, prefs, dark in
            for scenario: FeatureJourneyPeer.Scenario in [.empty, .skill, .denied, .offline, .legacy, .pending] {
                let peer = try FeatureJourneyPeer(scenario, folder: dark ? "connector" : "connectors")
                let client = await peer.client()
                let surface = try FeatureJourneyWindow(peer, client: client, folder: folder, dark: dark,
                                                       scale: dark ? 1 : 2, preferences: prefs)
                defer { surface.window.close() }
                let name = String(describing: scenario)
                switch scenario {
                case .empty:
                    try await surface.wait(name) {
                        surface.labels.contains(ccText("No features to configure.", "没有需要配置的功能。"))
                    }
                    #expect(surface.groups.isEmpty && surface.switches.isEmpty)
                case .skill:
                    try await surface.wait(name) { surface.groups == ["skill"] && surface.switches.count == 1 }
                    #expect(surface.switches.first?.isEnabled == true)
                default:
                    try await surface.wait(name) { surface.groups == surface.names && surface.switches.count == 9 }
                    try surface.verifyLayout()
                    #expect(surface.switches.allSatisfy { !$0.isEnabled })
                    if scenario == .offline {
                        #expect(surface.labels.contains(L10n.text("Retry")))
                    } else if scenario == .legacy {
                        #expect(peer.previews.isEmpty)
                    } else if scenario == .pending {
                        #expect(surface.labels.contains(ccText("Waiting for service approval", "等待服务方批准")))
                        #expect(surface.switches.allSatisfy { $0.state == .on })
                    }
                }
                try surface.capture(name + (dark ? "-zh-dark" : "-en-light"))
                #expect(surface.search?.isEnabled == true)
                #expect(surface.save == nil)
                #expect(peer.writes.isEmpty)
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_FEATURE_JOURNEY_DIR"] != nil))
    func narrowFeatureControlsAndClearDoNotEditTheDraft() async throws {
        try await exercise { folder, prefs, dark in
            let peer = try FeatureJourneyPeer()
            let client = await peer.client()
            let page = try FeatureJourneyWindow(peer, client: client, folder: folder, dark: dark,
                                                 scale: 2, preferences: prefs, width: 390, ui: 20)
            defer { page.window.close() }
            let suffix = dark ? "-zh-dark" : "-en-light"
            try await page.wait("compact") { page.groups == page.names && page.switches.count == 9 }
            try page.verifyLayout()
            try page.capture("compact" + suffix)
            try await page.filter("not-a-feature", count: 0, groups: [])
            try page.capture("no-match" + suffix)
            try await page.clear(count: 9)
            try await page.filter(ccText("YouTube channel", "YouTube 频道"), count: 3, groups: ["connector"])
            try page.capture("source" + suffix)
            #expect(peer.writes.isEmpty)
            #expect(page.save == nil)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_FEATURE_JOURNEY_DIR"] != nil))
    func disclosuresRemainScopedToTheEntryAcrossFilteringAndCancel() async throws {
        try await exercise { folder, prefs, dark in
            let peer = try FeatureJourneyPeer()
            let client = await peer.client()
            let page = try FeatureJourneyWindow(peer, client: client, folder: folder, dark: dark,
                                                 scale: 2, preferences: prefs, width: 390, ui: 20)
            defer { page.window.close() }
            let suffix = dark ? "-zh-dark" : "-en-light"
            try await page.wait("compact-expansion") { page.groups == page.names && page.switches.count == 9 }
            let view = "activation-advanced-view:uploads"
            let widget = "activation-advanced-widget:uploads"
            let first = try #require(page.node(view))
            let other = try #require(page.node(widget))
            func title(_ node: AnyObject) -> String { node.accessibilityLabel?() ?? node.accessibilityTitle?() ?? "" }
            #expect(title(first).contains(ccText("Recent uploads", "最近上传")))
            #expect(title(first) != title(other))

            let binding = try #require(peer.bindings.first { $0.activationKey == "view:uploads" })
            let edit = "edit-binding-" + binding.fieldID
            try page.press(view)
            try await page.wait("expanded") { page.node(edit) != nil }
            try await page.filter(ccText("Recent uploads", "最近上传"), count: 2, groups: ["view", "widget"])
            #expect(page.node(edit) != nil)
            try page.capture("same-name-expanded" + suffix)
            try await page.filter(ccText("YouTube channel", "YouTube 频道"), count: 3, groups: ["connector"])
            try page.press("activation-permissions-connector:youtube")
            try await page.wait("permissions") { page.labels.contains("subscriptions") }
            try page.capture("permissions" + suffix)
            try page.press("activation-permissions-connector:youtube")
            try page.press("activation-advanced-connector:youtube")
            let channel = try #require(peer.bindings.first { $0.activationKey == "connector:youtube" })
            try await page.wait("sources") { page.node("edit-binding-" + channel.fieldID) != nil }
            try page.capture("sources" + suffix)

            try await page.filter(ccText("Plan a YouTube playlist", "规划 YouTube 播放列表"), count: 1, groups: ["skill"])
            try page.press("activation-advanced-skill:youtube")
            try await page.wait("skill-help") {
                page.labels.contains(L10n.text("Type / in a new chat in this Area to choose a skill."))
            }
            try page.capture("skill-expanded" + suffix)
            try await page.filter(ccText("Recent uploads", "最近上传"), count: 2, groups: ["view", "widget"])
            try page.press(edit)
            try await page.wait("editing") { page.node("component-binding-cancel") != nil }
            try page.capture("binding" + suffix)
            try page.press("component-binding-cancel")
            try await page.wait("returned") { page.node(edit) != nil }
            try page.press(view)
            try await page.wait("collapsed") { page.node(edit) == nil }
            #expect(page.switches.map(\.state) == [.on, .on])
            #expect(peer.writes.isEmpty && page.save == nil)
            #expect(peer.previews.allSatisfy { $0["intent"]?["enabled"] == nil })
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_FEATURE_JOURNEY_DIR"] != nil))
    func firstJoinAndAccountOnlySurfacesKeepSeparateActions() async throws {
        try await exercise { folder, prefs, dark in
            let peer = try FeatureJourneyPeer(.skill)
            peer.item = peer.item.updating("memberAreas", .array([]))
            peer.bindings = []
            // A single available Area immediately opens setup, skipping the chooser.
            peer.workspace.state.areas.append(Area(name: "Design", icon: .book, sortOrder: 1))
            let client = await peer.client()
            let suffix = dark ? "-zh-dark" : "-en-light"
            let target = try peer.target()
            @MainActor func window(_ content: some View) throws -> FeatureJourneyWindow {
                try FeatureJourneyWindow(peer, client: client, folder: folder, dark: dark, scale: 2,
                                         preferences: prefs, width: dark ? 510 : 720, ui: dark ? 20 : 13,
                                         surface: AnyView(content))
            }
            let chooser = try window(ComponentSetupFlow(workspace: peer.workspace, target: target,
                close: {}, open: { _, _ in Issue.record("Unexpected destination") }))
            defer { chooser.window.close() }
            try await chooser.wait("choose-area") { chooser.node("setup-new-area") != nil }
            try chooser.capture("choose-area" + suffix)
            #expect(chooser.save == nil)
            var closed = false
            let join = try window(AreaJoinReview(workspace: peer.workspace, area: peer.area, client: client,
                                                item: peer.item, added: { Issue.record("Unexpected join") },
                                                close: { closed = true }))
            defer { join.window.close() }
            try await join.wait("area-join") { join.save != nil && join.search != nil && join.switches.count == 1 }
            #expect(join.nodes.filter { $0.accessibilityIdentifier?() == "activation-confirm" }.count == 1)
            #expect(join.labels.contains(ccText("Add and enable", "加入并启用")))
            #expect(join.labels.contains(ccText("Area: Coding", "领域　Coding")))
            try join.capture("area-join" + suffix)
            try join.press("area-join-cancel")
            try await join.wait("cancel-join") { closed }
            let accounts = try window(ComponentSettings(workspace: peer.workspace, accountsFor: peer.item, client: client))
            defer { accounts.window.close() }
            try await accounts.wait("accounts") { accounts.labels.contains(L10n.text("Connected accounts")) }
            #expect(accounts.save == nil && accounts.search == nil && accounts.switches.isEmpty)
            try accounts.capture("accounts-only" + suffix)
            #expect(peer.writes.isEmpty)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_FEATURE_JOURNEY_DIR"] != nil))
    func disablingDoesNotSendAnEditedOutOfRangeValue() async throws {
        try await exercise { folder, prefs, dark in
            let peer = try FeatureJourneyPeer(.skill)
            let schema = ComponentJSON.object(["type": .string("object"), "properties": .object([
                "threshold": .object(["type": .string("integer"), "maximum": .number(30),
                                      "title": .string(ccText("Threshold", "阈值"))])
            ])])
            peer.item = peer.item.updating("entryConfigurations", .object(["skill.youtube": schema]))
            let entry = try #require(peer.item["manifest"]?.items("skills").first)
            let initial = try #require(peer.bindings.first)
                .updating("configuration", .object(["threshold": .number(12)]))
                .updating("name", .string("Channel"))
            var saved = initial
            let client = ComponentClient(area: peer.area.id) { fields in
                let revision = ComponentJSON.number(Double(peer.revision))
                switch fields["action"] {
                case .string("catalog"):
                    return .object(["workspaceID": .string(peer.scope.uuidString), "areaEnabled": .bool(true),
                                    "memberships": .bool(true), "revision": revision, "installations": .array([peer.item]),
                                    "bindings": .array([saved])])
                case .string("revision"): return .object(["revision": revision])
                case .string("bind"):
                    let value = try #require(fields["binding"])
                    peer.writes.append(value)
                    #expect(fields["revision"] == revision)
                    #expect(value["id"] == initial["id"] && value["version"] == initial["version"])
                    saved = value.updating("version", .number(2))
                    peer.revision += 1
                    return .object([:])
                default: throw ServerError.invalidResponse
                }
            }
            await client.refresh()
            let session = try #require(ComponentBindingSession(client: client, revision: peer.revision, item: peer.item,
                                                               entry: entry, kind: "skill", existing: initial))
            var closed = false
            let editor = ComponentBindingEditor(workspace: peer.workspace, client: client, revision: session.revision,
                item: peer.item, entry: entry, draft: session.draft, close: { closed = true })
            let page = try FeatureJourneyWindow(peer, client: client, folder: folder, dark: dark, scale: 2,
                                                 preferences: prefs, width: 390, ui: 20, surface: AnyView(editor))
            defer { page.window.close() }
            let save = "component-binding-save"
            try await page.wait("initial-binding") { page.node(save)?.isAccessibilityEnabled?() == true }
            @MainActor func change(_ number: String) async throws {
                let edit = ccText("Edit Threshold", "编辑阈值")
                let button = try #require(page.nodes.first {
                    $0.accessibilityRole?() == .button && ($0.accessibilityLabel?() == edit || $0.accessibilityTitle?() == edit)
                })
                try #require(button.accessibilityPerformPress?() == true)
                try await page.wait("edit-threshold") { page.search != nil }
                let field = try #require(page.search)
                try #require(page.window.makeFirstResponder(field))
                let text = try #require(field.currentEditor() as? NSTextView)
                text.insertText(number, replacementRange: NSRange(location: 0, length: text.string.utf16.count))
                try #require(page.window.makeFirstResponder(nil))
                try await page.wait("commit-threshold") { page.labels.contains(number) }
            }
            try await change("31")
            try await page.wait("invalid") { page.node(save)?.isAccessibilityEnabled?() == false }
            let enabled = try #require(page.switches.first)
            try #require(enabled.state == .on)
            _ = enabled.accessibilityPerformPress()
            try await page.wait("disabled-invalid") { enabled.state == .off }
            #expect(page.node(save)?.isAccessibilityEnabled?() == false)
            try page.capture(dark ? "invalid-zh" : "invalid-en")
            #expect(peer.writes.isEmpty)
            try await change("30")
            try await page.wait("valid") { page.node(save)?.isAccessibilityEnabled?() == true }
            try page.press(save)
            try await page.wait("binding-saved") { closed && peer.writes.count == 1 }
            #expect(saved["enabled"] == .bool(false))
            #expect(saved["configuration"] == .object(["threshold": .number(30)]))
            #expect(client.bindings == [saved])
        }
    }

    /// AIDES_FEATURE_JOURNEY_PACKAGES contains connector/component and
    /// connectors/component extracted from the old and new YouTube commits.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_FEATURE_JOURNEY_DIR"] != nil &&
                       ProcessInfo.processInfo.environment["AIDES_FEATURE_JOURNEY_PACKAGES"] != nil))
    func bothYouTubeManifestsUseIdenticalNativeControls() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_FEATURE_JOURNEY_PACKAGES"])
        let root = URL(fileURLWithPath: path, isDirectory: true)
        try await exercise { folder, prefs, dark in
            for layout in ["connector", "connectors"] {
                let source = root.appending(path: layout).appending(path: "component")
                let peer = try FeatureJourneyPeer(.pending, folder: layout, package: source)
                let client = await peer.client()
                let screen = try FeatureJourneyWindow(peer, client: client, folder: folder, dark: dark,
                                                      scale: layout == "connector" ? 1 : 2, preferences: prefs)
                defer { screen.window.close() }
                try await screen.wait("youtube-\(layout)") { screen.groups == screen.names && screen.switches.count == 15 }
                let suffix = layout + (dark ? "-zh-dark" : "-en-light")
                #expect(screen.labels.contains(dark ? "连接器" : "Connectors"))
                #expect(!screen.labels.contains { $0.hasSuffix(" (pending approval)") || $0.hasSuffix("（待审批）") })
                try screen.capture("youtube-" + suffix)
                try screen.verifyLayout()
                let expected = ["connector:youtubepublic-search"] +
                    ["subscriptions", "uploads", "playlists", "items", "preview", "create", "add", "move", "remove"]
                        .map { "connector:youtube-" + $0 } +
                    ["skill:youtube", "view:search", "view:subscriptions", "view:library", "widget:uploads"]
                #expect(screen.switchIDs == expected.map { "activation-" + $0 })
                #expect(screen.labels.contains(ccText("Waiting for service approval", "等待服务方批准")))
                #expect(screen.switches.allSatisfy { $0.state == .on })
                #expect(zip(screen.switches, screen.switchIDs).filter { $0.0.isEnabled }.map { $0.1 } == ["activation-skill:youtube"])
                try await screen.filter("Browse my subscriptions", count: 1, groups: ["connector"])
                #expect(screen.labels.contains { $0.contains(ccText("YouTube channel", "YouTube 频道")) })
                #expect(screen.switchIDs.first == "activation-connector:youtube-subscriptions")
                try screen.capture("youtube-filter-" + suffix)
                try await screen.clear(count: 15)
                #expect(peer.writes.isEmpty)
            }
        }
    }
}
#endif
