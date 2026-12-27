#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// In-process accessibility presses go through the shipping card, add sheet,
/// preview, commit and readback. The transport and all memberships are synthetic.
extension ComponentManagementTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_COMPONENT_EVIDENCE"] != nil))
    func nativeMemberCardJourney() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_COMPONENT_EVIDENCE"])
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let suite = "aides.cards." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let localization = DesktopLocalization(preferences: preferences)
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        try await DesktopLocalization.$shared.withValue(localization) {
            for dark in [false, true] {
                let language: AppLanguage = dark ? .simplifiedChinese : .english
                let restore = useWindowLanguage(language)
                defer { restore() }
                localization.language = language
                try await exerciseCards(dark: dark, folder: folder)
                try await exerciseInput(dark: dark, folder: folder)
            }
        }
    }

    private func exerciseInput(dark: Bool, folder: URL) async throws {
        let item = try #require(ManagementHost().packages.last)
        var requests = 0
        let card = AreaComponentCard(item: item, mode: .candidate(added: false, busy: false, enabled: true) {
            requests += 1
        })
        .frame(width: 344)
        .environment(\.appearsActive, true)
        .environment(\.colorScheme, dark ? .dark : .light)
        let surface = CardWindow(card, dark: dark, folder: folder, size: NSSize(width: 380, height: 220))
        defer { surface.window.close() }
        let window = surface.window
        let id = "add-" + item.fieldID
        try await surface.wait("keyboard candidate") { surface.button(id) != nil }
        let control = try #require(surface.button(id))
        let frame = try #require(control.accessibilityFrame?())
        let first = try #require(window.contentView?.nextValidKeyView)
        try #require(window.makeFirstResponder(nil))
        try await surface.capture("card-rest")
        try surface.click(frame)
        #expect(requests == 0)
        try #require(window.makeFirstResponder(first))
        try await surface.capture("card-keyboard")
        let focused = try #require(surface.button(id))
        #expect(focused.accessibilityFrame?() == frame)
        let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49))
        window.sendEvent(key)
        #expect(requests == 1)
        try surface.click(frame)
        try await Task.sleep(for: .milliseconds(140))
        #expect(requests == 2)
    }

    private func exerciseCards(dark: Bool, folder: URL) async throws {
        let host = ManagementHost()
        let media = try await host.prepareCards(locale: dark ? "zh" : "en")
        defer { media.reset() }
        let workspace = Workspace(preview: true)
        workspace.deviceID = host.device
        workspace.state.areas = [host.area]
        let client = host.makeClient()
        let peer = host.makeClient()
        await client.refresh()
        await peer.refresh()
        let initial = client.members
        let candidates = client.installations.filter { !client.isMember($0) }
        try #require(initial.count == 2 && candidates.count == 3)
        var managed: [ComponentJSON] = []
        let section = AreaComponentsSection(workspace: workspace, area: host.area, client: client) {
            managed.append($0)
        }
        .environment(media)
        .environment(\.appearsActive, true)
        .environment(\.locale, L10n.locale)
        .environment(\.colorScheme, dark ? .dark : .light)
        .desktopColors()
        let surface = CardWindow(section, dark: dark, folder: folder)
        defer { surface.window.close() }
        let manageID = "area-manage-" + initial[0].fieldID
        let removeID = "context-remove-" + initial[0].fieldID
        let added = ccText("Added", "已添加")
        try await surface.wait("initial members") { surface.button(manageID) != nil }
        try await surface.capture("members")
        let labels = surface.labels()
        #expect(labels.contains(ccText("Add installed components to this Area", "添加已安装组件到此区域")))
        #expect(!labels.contains(added))
        #expect(!labels.joined().contains(initial[0].componentSummary))
        #expect(surface.button("area-component-management") == nil)
        #expect(surface.button("area-components-enabled") == nil)
        for capability in AreaCardCapability.allCases {
            #expect(labels.contains { $0.contains(capability.title) })
        }
        let control = try #require(surface.button(manageID))
        let left = try #require(control.accessibilityFrame?())
        let right = try #require(surface.button("area-manage-" + initial[1].fieldID)?.accessibilityFrame?())
        let remove = try #require(surface.button(removeID)?.accessibilityFrame?())
        #expect(remove.maxX <= left.minX && left.maxX < right.minX)
        #expect(abs(left.midY - right.midY) < 28)
        try await surface.press(manageID)
        #expect(managed == [initial[0]])
        #expect(host.writes.isEmpty)
        try await surface.press("area-add-components")
        for (index, item) in candidates.prefix(2).enumerated() {
            let button = "add-" + item.fieldID
            try await surface.wait("candidate \(index)") { surface.button(button) != nil }
            if index == 0 {
                try await surface.capture("add")
                #expect(surface.button("add-" + initial[0].fieldID) == nil)
                #expect(!surface.labels().contains(added))
            }
            try await surface.press(button)
            try await surface.wait("receipt \(index)") {
                client.members.count == initial.count + index + 1 && surface.button(button) == nil &&
                    surface.labels().filter { $0 == added }.count == index + 1
            }
            try await surface.capture("added-\(index + 1)")
            #expect(host.writes.count == index + 1)
            #expect(host.writes.last?["installation"] == item["id"])
            #expect(host.writes.last?["generation"] == item["generation"])
            #expect(host.writes.last?["revision"] == .number(Double(10 + index)))
        }
        try await surface.press("area-add-done")
        try await surface.wait("return to members") { surface.button(manageID) != nil }
        try await surface.capture("members-after-add")
        #expect(!surface.labels().contains(added))
        await peer.refresh()
        #expect(client.members == peer.members)
        try await surface.press("area-add-components")
        try await surface.wait("reopened candidates") { surface.button("add-" + candidates[2].fieldID) != nil }
        try await surface.capture("reopened")
        for item in candidates.prefix(2) {
            #expect(surface.button("add-" + item.fieldID) == nil)
            #expect(!surface.labels().joined().contains(item.componentName))
        }
        #expect(!surface.labels().contains(added))
        try await surface.press("area-add-done")
        for cancel in [true, false] {
            try await surface.press(removeID)
            try await surface.wait("remove confirmation") { surface.window.attachedSheet?.isVisible == true }
            let confirmation = try #require(surface.window.attachedSheet)
            let cancelButton = try #require(surface.alertButtons.first { $0.title == L10n.text("Cancel") })
            let confirmButton = try #require(surface.alertButtons.first { $0.title == AreaComponentRemoval.label })
            #expect(confirmation.defaultButtonCell === cancelButton.cell)
            if cancel { try await surface.capture("remove-review") }
            (cancel ? cancelButton : confirmButton).performClick(nil)
            try await surface.wait("removal decision") {
                surface.window.attachedSheet == nil && !client.busy && client.members.count == (cancel ? 4 : 3)
            }
            #expect(host.writes.count == (cancel ? 2 : 3))
            #expect(client.isMember(client.installations[0]) == cancel)
        }
        try await surface.capture("members-after-remove")
        await peer.refresh()
        #expect(peer.members == client.members)
        #expect(peer.installations.count == 5)
        #expect(managed == [initial[0]])
        #expect(host.writes.compactMap { $0["action"]?.stringValue } == ["activate", "activate", "leave"])
    }
}

private extension ManagementHost {
    /// Exercise the installed icon path with the checked-in, unmodified public
    /// artwork seed. This test does not request a live catalog or install a package.
    func prepareCards(locale: String) async throws -> CenterMedia {
        activation = true
        let seed = try #require(await CenterSeed.load(locale: locale))
        let names = ["youtube", "github", "calendar", "finance", "tasks"]
        var entries = [ComponentJSON]()
        var selections = ComponentClient.Payload()
        packages = try names.enumerated().map { index, name in
            let row = try #require(seed.index.items("entries").first { $0.fieldID == name })
            let entry = row.updating("repository", .string("Aides-Project/comp-" + name))
            entries.append(entry)
            let id = UUID().uuidString
            let generation = UUID().uuidString
            selections[name] = .object(["status": .string("installed"), "installation": .string(id),
                                        "generation": .string(generation)])
            var manifest = ComponentJSON.object(["id": .string(name), "name": .string(entry.fieldName),
                "description": .string(entry.text("summary")), "version": .string(entry.text("version"))])
            if index < 2 {
                joined.insert(id)
                for kind in index == 0 ? ["connectors", "skills", "views", "widgets"] : ["connectors", "views"] {
                    manifest = manifest.updating(kind, .array([.object(["id": .string(name)])]))
                }
            }
            return entry.updating("id", .string(id)).updating("generation", .string(generation))
                .updating("official", .bool(true)).updating("source", .string("github")).updating("manifest", manifest)
        }
        let snapshot = ComponentJSON.object(["entries": .array(entries), "workspaceID": .string(workspace.uuidString),
            "deviceID": .string(device.uuidString), "centerVersion": .number(1), "catalogRevision": .number(1),
            "selections": .object(selections)])
        let media = CenterMedia(pipeline: ImagePipeline(store: ImageStore(directory: nil)))
        await media.prepare(locale: locale)
        await media.bind(client: makeClient(), catalog: snapshot, locale: locale)
        for item in packages {
            #expect(media.hasArt(for: media.entry(for: item), kind: "color"))
        }
        return media
    }
}

private final class CardHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor private struct CardWindow {
    let window: NSWindow
    let folder: URL
    let suffix: String

    init(_ content: some View, dark: Bool, folder: URL, size: NSSize = NSSize(width: 820, height: 610)) {
        self.folder = folder
        suffix = dark ? "-zh-dark" : "-en-light"
        let bounds = NSRect(origin: .zero, size: size)
        let typography = DesktopTypography(ui: 15)
        let root = content
            .frame(width: bounds.width, height: bounds.height)
            .background(Color(nsColor: .windowBackgroundColor))
            .environment(\.desktopTypography, typography)
            .font(typography.uiFont(.body))
        window = NSWindow(contentRect: bounds, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = CardHostingView(rootView: root)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.orderBack(nil)
    }

    private var current: NSWindow { window.attachedSheet ?? window }

    private func nodes() -> [AnyObject] {
        guard let view = current.contentView else { return [] }
        view.layoutSubtreeIfNeeded()
        var windows: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows)
        _ = view.accessibilityHitTest(current.convertPoint(toScreen: .init(x: 24, y: 24)))
        var stack = [view as AnyObject]
        var seen = Set<ObjectIdentifier>()
        var results = [AnyObject]()
        while let item = stack.popLast(), seen.count < 800 {
            guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
            results.append(item)
            stack += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
        }
        return results
    }

    var alertButtons: [NSButton] {
        guard let view = window.attachedSheet?.contentView else { return [] }
        func controls(_ view: NSView) -> [NSButton] {
            if let button = view as? NSButton { return [button] }
            return view.subviews.flatMap { controls($0) }
        }
        return controls(view).filter(\.isEnabled)
    }

    func labels() -> [String] {
        nodes().compactMap { node in
            // SwiftUI static text can expose AXValue without conforming to
            // NSAccessibilityProtocol, including combined name + capability rows.
            if node.accessibilityRole?() == .staticText, let text: String = node.accessibilityValue?() {
                return text
            }
            return node.accessibilityLabel?() ?? node.accessibilityTitle?()
        }
    }

    func button(_ id: String) -> AnyObject? {
        nodes().first {
            $0.accessibilityIdentifier?() == id && $0.isAccessibilityEnabled?() != false &&
            $0.accessibilityFrame?().isEmpty == false
        }
    }

    func wait(_ stage: String, for condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition() {
            if ContinuousClock.now >= deadline {
                try captureNow("failed-" + stage)
                Issue.record("Card window stalled at \(stage). Visible labels: \(labels())")
                throw ServerError.invalidResponse
            }
            try await Task.sleep(for: .milliseconds(80))
        }
    }

    func click(_ frame: NSRect) throws {
        let point = window.convertPoint(fromScreen: .init(x: frame.midX, y: frame.midY))
        for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            window.sendEvent(event)
        }
    }

    func press(_ id: String) async throws {
        try await wait(id) { button(id) != nil }
        let target = try #require(button(id))
        try #require(target.accessibilityPerformPress?() == true)
        try await Task.sleep(for: .milliseconds(250))
    }

    func capture(_ stage: String) async throws {
        try await Task.sleep(for: .milliseconds(220))
        try captureNow(stage)
    }

    private func captureNow(_ stage: String) throws {
        let view = try #require(current.contentView)
        view.layoutSubtreeIfNeeded()
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        if alertButtons.isEmpty {
            view.cacheDisplay(in: view.bounds, to: bitmap)
        } else {
            // Offscreen system alert materials have no backing surface.
            let context = try #require(NSGraphicsContext(bitmapImageRep: bitmap))
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = context
            view.effectiveAppearance.performAsCurrentDrawingAppearance {
                NSColor.windowBackgroundColor.setFill()
                view.bounds.fill()
                view.displayIgnoringOpacity(view.bounds, in: context)
            }
        }
        let bytes = try #require(bitmap.representation(using: .png, properties: [:]))
        try bytes.write(to: folder.appending(path: stage + suffix + ".png"))
    }
}
#endif
