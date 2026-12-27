#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// Never start a local server or use a saved connection. Keep polls pending
/// until the synthetic peer is torn down.
private final class SidebarOfflineTransport: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {}
    override func stopLoading() {}
}

@MainActor
@Suite(.serialized)
struct ProjectSidebarWindowTests {
    @Test func pixelAlignedHalfIndentAtEveryInterfaceSize() {
        for size in DesktopTypography.uiRange {
            let type = DesktopTypography(ui: size)
            for scale: CGFloat in [1, 2] {
                let inset = ProjectSidebarRow.chatIndent(typography: type, displayScale: scale)
                #expect(inset * scale == (type.controlHeight(22) * scale / 2).rounded())
            }
        }
    }

    @Test func projectActionsRequireAnActiveInteractionEvenWhenSelected() {
        let actions = SidebarRowActions.project(enabled: true, id: UUID(), activityEnabled: true,
                                                activity: {}, settings: {}, newChat: {})
        func show(_ hover: Bool, active: Bool = true, enabled: Bool = true,
                  keyboard: Bool = false, reader: Bool = false) -> Bool {
            actions.showsActions(active: active, enabled: enabled, hovered: hover,
                                 keyboardFocused: keyboard, readerFocused: reader, selected: true)
        }
        #expect(!show(false))
        #expect(show(true))
        #expect(!show(true, active: false))
        #expect(!show(true, enabled: false))
        #expect(show(false, keyboard: true))
        #expect(show(false, reader: true))
        #expect(!show(false, active: false, keyboard: true, reader: true))
        let archive = SidebarRowActions.archive(enabled: true, action: {})
        #expect(archive.showsActions(active: true, enabled: true, hovered: false,
                                     keyboardFocused: false, readerFocused: false, selected: true))
    }

    @Test func activityIsBoundToAnExistingProjectInTheCurrentSession() throws {
        let area = Area(name: "Plans", icon: .book, sortOrder: 0)
        let project = Project(name: "Log", areaID: area.id)
        let workspace = Workspace()
        var state = AppState()
        state.areas = [area]
        state.projects = [project]
        let session = try connect(workspace, state)
        defer {
            workspace.stopTestPeer()
            session.invalidateAndCancel()
        }
        func target() -> ProjectSidebarActivity? { ProjectSidebarActivity(workspace: workspace, project: project) }
        let request = try #require(target())
        #expect(request.area == area.id && request.project == project.id)
        #expect(request.session == ChatSession(workspace))
        #expect(ProjectSidebarActivity(workspace: workspace, project: Project(name: "Legacy")) == nil)
        workspace.state.projects[0].areaID = UUID()
        #expect(target() == nil)
        workspace.state.projects = []
        #expect(target() == nil)
        workspace.state.projects = [project]
        workspace.state.areas = []
        #expect(target() == nil)
        workspace.state.areas = [area]
        workspace.isConnected = false
        #expect(target() == nil)
        let preview = Workspace(preview: true)
        preview.state = state
        #expect(ProjectSidebarActivity(workspace: preview, project: project) == nil)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_NAV_PROOF"] != nil))
    func nativeProjectRows() async throws {
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_NAV_PROOF"])
        let output = URL(fileURLWithPath: path, isDirectory: true)
        for size in [11, 13, 20] {
            try await measure(size, output: output)
        }
        try await exerciseActions(output: output)
    }

    private func connect(_ workspace: Workspace, _ state: AppState) throws -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SidebarOfflineTransport.self]
        let session = URLSession(configuration: config)
        workspace.testingAppleRegistry = { AppleServiceRegistry([], session: { .interactive }, permits: { _, _ in false }) }
        let cursor = SyncCursor(workspaceID: UUID(), generation: UUID(), position: 0)
        do {
            try ServerClient.$testSession.withValue(session) {
                try workspace.activateTestPeer(.init(state: state, cursor: cursor, progress: []), device: UUID())
            }
            return session
        } catch {
            workspace.stopTestPeer()
            session.invalidateAndCancel()
            throw error
        }
    }

    private func measure(_ size: Int, output: URL) async throws {
        let type = DesktopTypography(ui: size)
        let area = Area(name: "Plans", icon: .book, sortOrder: 0)
        let project = Project(name: "Planning 项目 · Weekly planning and documentation archive 2026", areaID: area.id)
        let nested = Chat(title: "Project chat", role: .task, projectID: project.id, areaID: area.id)
        let direct = Chat(title: "Area chat", role: .task, areaID: area.id)
        let workspace = Workspace()
        workspace.state.projects = [project]
        workspace.state.areas = [area]
        // A disconnected editor and a connected read-only viewer exercise
        // opposite permission combinations with the same real project row.
        let readOnly = size == 20
        let session = readOnly ? try connect(workspace, workspace.state) : nil
        defer {
            if let session {
                workspace.stopTestPeer()
                session.invalidateAndCancel()
            }
        }
        var events: [String] = []
        let expansion = ProjectExpansion()
        let rows = VStack(alignment: .leading, spacing: 3) {
            ProjectSidebarRow(workspace: workspace, project: project, title: project.name,
                              chats: [nested], selection: nil, canEdit: !readOnly,
                              collapsed: Binding(get: { expansion.collapsed }, set: { expansion.collapsed = $0 }),
                              newChat: { events.append("new") }, archiveChat: { _ in events.append("archive") },
                              openChat: { _ in events.append("open") })
            ChatSidebarRows(chats: [direct], selection: nil, canArchive: true,
                            archiveChat: { _ in events.append("archive") }, openChat: { _ in events.append("open") })
        }
        .frame(width: size == 11 ? 188 : 280, height: 140, alignment: .topLeading)
        .environment(\.desktopTypography, type)
        let fixture = SidebarWindow(rows, dark: size == 20)
        defer { fixture.window.close() }
        try await fixture.settle()
        let nodes = fixture.nodes()
        let nestedFrame = try #require(nodes.first { $0.label == nested.title }?.frame)
        let directFrame = try #require(nodes.first { $0.label == direct.title }?.frame)
        let scale = fixture.window.backingScaleFactor
        let actual = nestedFrame.minX - directFrame.minX
        let expected = (type.controlHeight(22) * scale / 2).rounded() / scale
        #expect(abs(actual - expected) < 0.01)
        print("Sidebar Interface \(size) at \(scale)x, original \(type.controlHeight(22)), measured \(actual)")
        let row = try #require(nodes.first { $0.id == "project-settings-row-" + project.id.uuidString })
        #expect(row.label.contains(project.name))
        let activity = nodes.filter { $0.id == "project-activity-" + project.id.uuidString }
        #expect(activity.count == 1)
        #expect(activity.first?.enabled == readOnly)
        for action in ["settings", "new-chat"] {
            let target = try #require(nodes.first { $0.id == "project-" + action + "-" + project.id.uuidString })
            #expect(target.enabled == !readOnly)
        }
        let icon = try #require(activity.first)
        #expect(abs(icon.frame.midY - row.frame.midY) < 1)
        try fixture.save("project-expanded-\(size)", in: output)
        try fixture.click(row.frame)
        try await fixture.settle()
        #expect(expansion.collapsed == [project.id])
        let folded = fixture.nodes()
        #expect(!folded.contains { $0.label == nested.title })
        #expect(folded.contains { $0.label == direct.title })
        #expect(folded.contains { $0.id == "project-activity-" + project.id.uuidString && $0.enabled == readOnly })
        if size == 13 { try fixture.save("project-collapsed", in: output) }
        if readOnly {
            try await fixture.tab(to: row)
            try await fixture.tab(to: icon)
            try fixture.save("project-read-only", in: output)
            try await fixture.tab(to: row, backwards: true)
            try fixture.space()
        } else {
            try fixture.click(row.frame)
        }
        try await fixture.settle()
        #expect(expansion.collapsed.isEmpty)
        #expect(fixture.nodes().contains { $0.label == nested.title })
        #expect(events.isEmpty)
    }

    private func exerciseActions(output: URL) async throws {
        let id = UUID()
        var events: [String] = []
        let actions = SidebarRowActions.project(enabled: true, id: id, activityEnabled: true,
            activity: { events.append("activity") }, settings: { events.append("settings") },
            newChat: { events.append("new") })
        let row = SidebarListRow(selected: true, rowActions: actions, labelHelp: "Planning",
                                 action: { events.append("toggle") }) {
            Label("Planning", systemImage: "folder")
        }.frame(width: 280, height: 50)
        let fixture = SidebarWindow(row)
        defer { fixture.window.close() }
        try await fixture.settle()
        let nodes = fixture.nodes()
        let controls = try ["activity", "settings", "new-chat"].map { key in
            try #require(nodes.first { $0.id == "project-" + key + "-" + id.uuidString })
        }
        #expect(controls.map(\.label) == [L10n.text("Activity"), L10n.text("Project Settings"), L10n.text("New Chat")])
        #expect(controls.allSatisfy { $0.enabled && $0.frame.size == controls[0].frame.size })
        #expect(controls[0].frame.maxX < controls[1].frame.minX)
        #expect(controls[1].frame.maxX < controls[2].frame.minX)
        let title = try #require(nodes.first { $0.id == "project-settings-row-" + id.uuidString })
        #expect(fixture.window.makeFirstResponder(nil))
        try await fixture.settle()
        try fixture.save("project-rest", in: output)
        for control in controls { try fixture.click(control.frame) }
        try await fixture.settle()
        #expect(events.isEmpty)
        try await fixture.tab(to: title)
        let first = try #require(fixture.window.firstResponder as? NSView)
        try fixture.save("project-focus", in: output)
        for control in controls {
            try await fixture.tab(to: control)
            try fixture.space()
        }
        try await fixture.settle()
        #expect(events == ["activity", "settings", "new"])
        events.removeAll()
        for control in controls {
            #expect(fixture.window.makeFirstResponder(first))
            try await fixture.settle()
            try fixture.click(control.frame)
            try await fixture.settle()
        }
        #expect(events == ["activity", "settings", "new"])
        events.removeAll()
        for control in controls {
            let pressed = control.element.accessibilityPerformPress?()
            #expect(pressed == true)
            try await fixture.settle()
        }
        #expect(events == ["activity", "settings", "new"])
        events.removeAll()
        let inactive = SidebarWindow(row, active: false)
        defer { inactive.window.close() }
        try await inactive.settle()
        for control in controls { try inactive.click(control.frame) }
        #expect(events.isEmpty)
    }
}

@MainActor
@Observable
private final class ProjectExpansion {
    var collapsed = Set<UUID>()
}

private final class ProjectTestHost<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
private struct SidebarWindow {
    struct Node {
        let id: String
        let label: String
        let enabled: Bool
        let frame: NSRect
        let element: AnyObject
    }

    let window: NSWindow
    let host: NSView

    init(_ content: some View, active: Bool = true, dark: Bool = false) {
        let root = ProjectTestHost(rootView: content
            .background(Color(nsColor: .windowBackgroundColor))
            .environment(\.colorScheme, dark ? .dark : .light)
            .environment(\.appearsActive, active))
        window = NSWindow(contentRect: .init(origin: .zero, size: root.fittingSize),
                          styleMask: .titled, backing: .buffered, defer: false)
        host = root
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = root
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.orderBack(nil)
    }

    func settle() async throws {
        try await Task.sleep(for: .milliseconds(220))
        host.layoutSubtreeIfNeeded()
    }

    func nodes() -> [Node] {
        var windows: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows)
        _ = host.accessibilityHitTest(window.convertPoint(toScreen: .init(x: 30, y: 20)))
        var pending = [host as AnyObject]
        var result = [Node]()
        var seen = Set<ObjectIdentifier>()
        while let item = pending.popLast(), seen.count < 200 {
            guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
            pending += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
            guard let frame = item.accessibilityFrame?(), !frame.isEmpty else { continue }
            let label = item.accessibilityLabel?() ?? item.accessibilityTitle?() ?? ""
            result.append(Node(id: item.accessibilityIdentifier?() ?? "", label: label,
                               enabled: item.isAccessibilityEnabled?() != false,
                               frame: window.convertFromScreen(frame), element: item))
        }
        return result
    }

    func click(_ frame: NSRect) throws {
        for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(with: kind, location: .init(x: frame.midX, y: frame.midY),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            window.sendEvent(event)
        }
    }

    // After a SwiftUI row disappears, AppKit rebuilds the key loop lazily.
    // Navigate through the window as Tab does, then compare the actual focus
    // with the target button published to accessibility in window coordinates.
    func tab(to target: Node, backwards: Bool = false) async throws {
        if backwards { window.selectPreviousKeyView(nil) }
        else { window.selectNextKeyView(nil) }
        try await settle()
        let focused = try #require(window.firstResponder as? NSView)
        let frame = focused.convert(focused.bounds, to: nil)
        try #require(target.frame.contains(CGPoint(x: frame.midX, y: frame.midY)), "Expected focus on \(target.id)")
    }

    func space() throws {
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49))
        window.sendEvent(event)
    }

    func save(_ name: String, in folder: URL) throws {
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let bytes = try #require(rep.representation(using: .png, properties: [:]))
        try bytes.write(to: folder.appending(path: name + ".png"))
    }
}
#endif
