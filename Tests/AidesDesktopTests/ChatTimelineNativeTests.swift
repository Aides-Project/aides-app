#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// The synthetic window controls just the occlusion signal. A locked or
/// unattended test machine otherwise cannot exercise the visible branch.
/// AIDES_CHAT_TIMELINE_LIVE=1 requires actual WindowServer visibility.
@MainActor private final class TimelineWindow: NSWindow {
    var simulated: Bool? {
        didSet { NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: self) }
    }

    override var occlusionState: NSWindow.OcclusionState {
        guard let simulated else { return super.occlusionState }
        return simulated ? [.visible] : []
    }
}

/// Real ChatView with an isolated workspace supplied by the caller.
@MainActor final class ChatTimelineFixture {
    let window: NSWindow
    let host: NSView

    init(workspace: Workspace, chat: Chat, width: CGFloat = 860, height: CGFloat = 740,
         dark: Bool = false, type: DesktopTypography = .init(), accent: Color = .blue,
         selection: SelectionContext? = nil, draftAttachments: [ChatFileAttachment] = [],
         windowPreferences: UserDefaults? = nil) {
        _ = NSApplication.shared
        let size = NSSize(width: width, height: height)
        let scheme: ColorScheme = dark ? .dark : .light
        let timeline = Timeline(workspace: workspace, id: chat.id, files: draftAttachments)
        if let windowPreferences {
            let root = timeline
                .menuStyle(.borderlessButton)
                .frame(width: width, height: height)
                .environment(\.selectionContext, selection)
                .desktopWindowStyle()
                .defaultAppStorage(windowPreferences)
            host = NSHostingView(rootView: root)
        } else {
            let root = timeline
                .buttonStyle(.desktopFlat)
                .menuStyle(.borderlessButton)
                .frame(width: width, height: height)
                .background(DesktopSurface.chat(in: scheme))
                .environment(\.selectionContext, selection)
                .environment(\.desktopTypography, type)
                .environment(\.desktopAccent, DesktopAccent(accent))
                .environment(\.colorScheme, scheme)
                .environment(\.locale, L10n.locale)
                .font(type.uiFont(.body))
                .tint(accent)
            host = NSHostingView(rootView: root)
        }
        let shell = TimelineWindow(contentRect: .init(origin: .zero, size: size), styleMask: [.titled, .closable],
                                   backing: .buffered, defer: false)
        let live = ProcessInfo.processInfo.environment["AIDES_CHAT_TIMELINE_LIVE"] == "1"
        shell.simulated = live ? nil : true
        window = shell
        window.isReleasedWhenClosed = false
        if windowPreferences == nil {
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        }
        window.ignoresMouseEvents = true
        window.alphaValue = live ? 0.1 : 0
        window.hasShadow = false
        window.contentView = host
        if live { window.orderFront(nil) } else { window.orderBack(nil) }
    }

    func simulateVisibility(_ visible: Bool) {
        guard let shell = window as? TimelineWindow, shell.simulated != nil else { return }
        shell.simulated = visible
    }

    private struct Timeline: View {
        let workspace: Workspace
        let id: UUID
        @ViewState var files: [ChatFileAttachment]
        @ViewState private var draft = ""

        var body: some View {
            if let chat = workspace.state.chats.first(where: { $0.id == id }) {
                ChatView(workspace: workspace, chat: chat, draft: $draft, draftAttachments: $files, composition: nil)
                    .id(chat.id)
            }
        }
    }

    func find<T: NSView>(_ type: T.Type) -> [T] {
        var matches = [T]()
        func visit(_ node: NSView) {
            if let item = node as? T { matches.append(item) }
            node.subviews.forEach(visit)
        }
        visit(host)
        return matches
    }

    /// Restrict accessibility navigation to the hosting view of this test.
    func press(_ identifier: String, sourceLocation: Testing.SourceLocation = #_sourceLocation) async throws {
        try await waitForElement(sourceLocation: sourceLocation) {
            $0.accessibilityIdentifier?() == identifier && $0.accessibilityPerformPress?() == true
        }
    }

    func waitForElement(sourceLocation: Testing.SourceLocation = #_sourceLocation,
                        matching condition: (AnyObject) -> Bool) async throws {
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        try await settle(sourceLocation: sourceLocation) {
            _ = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
            _ = host.accessibilityHitTest(window.convertPoint(toScreen: .init(x: 20, y: 20)))
            var pending: [AnyObject] = [host]
            var seen = Set<ObjectIdentifier>()
            while let item = pending.popLast(), seen.count < 1_000 {
                guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
                if condition(item) { return true }
                pending += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
            }
            return false
        }
    }

    func settle(sourceLocation: Testing.SourceLocation = #_sourceLocation,
                until ready: () -> Bool = { true }) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        repeat {
            try await Task.sleep(for: .milliseconds(60))
            host.layoutSubtreeIfNeeded()
            if ready() { return }
        } while ContinuousClock.now < deadline
        // Point failures at the specific wait, and distinguish an occluded live
        // window from missing content without logging any chat text.
        let mode = (window as? TimelineWindow)?.simulated == nil ? "live" : "simulated"
        let exposed = window.occlusionState.contains(.visible)
        try #require(ready(), "Timeline timeout (\(mode), ordered: \(window.isVisible), unoccluded: \(exposed))",
                     sourceLocation: sourceLocation)
    }

    /// Cache only this fixture's content, never a screen or another window.
    func capture(to output: URL) throws {
        let pixels = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(host.bounds.width),
            pixelsHigh: Int(host.bounds.height), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        host.cacheDisplay(in: host.bounds, to: pixels)
        let image = try #require(pixels.representation(using: .png, properties: [:]))
        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        try image.write(to: output, options: .atomic)
    }
}

@MainActor
struct ChatTimelineNativeTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_CHAT_TIMELINE_NATIVE"] == "1"))
    func mixedReplyInRealChatTimeline() async throws {
        let workspace = Workspace(preview: true)
        workspace.state = AppState()
        let model = ModelProfile(name: "Test model", kind: .mock, endpoint: "", model: "context-fixture")
        workspace.state.models = [model]
        var chat = Chat(title: "Practice log", role: .task)
        chat.modelID = model.id
        let table: ComponentJSON = .object([
            "columns": .array([.string("Day"), .string("Minutes")]),
            "rows": .array([.array([.string("Monday"), .number(20)]), .array([.string("Tuesday"), .number(30)])])
        ])
        let fallback = "Legacy summary only"
        let reply = Message(fallback, role: .assistant, presentation: .init(blocks: [
            .init(id: "m", kind: "markdown", fallback: "Trend", text: "Practice increased by **10 minutes**."),
            .init(id: "t", kind: "table", fallback: "20, 30", payload: table),
            .init(id: "s", kind: "future", fallback: "Total practice time · 50 minutes")
        ]))
        chat.messages = [Message("Compare the last two days.", role: .user), reply]
        workspace.state.chats = [chat]
        for width: CGFloat in [864, 460] {
            let fixture = ChatTimelineFixture(workspace: workspace, chat: chat, width: width, dark: width < 500,
                                              type: .init(ui: 15, content: 18))
            defer { fixture.window.close() }
            try await fixture.settle { fixture.find(NSTableView.self).contains { $0.numberOfRows == 2 } }
            let tableView = try #require(fixture.find(NSTableView.self).first { $0.numberOfRows == 2 })
            #expect(tableView.tableColumns.map(\.title) == ["Day", "Minutes"])
            tableView.selectRowIndexes([1], byExtendingSelection: false)
            try await fixture.settle()
            #expect(tableView.selectedRow == 1)
            let texts = fixture.find(SelectionTextView.self).map(\.string)
            #expect(texts.filter { $0.contains("50 minutes") }.count == 1)
            #expect(!texts.contains(fallback))
            if let path = ProcessInfo.processInfo.environment["AIDES_CHAT_TIMELINE_EVIDENCE"] {
                try fixture.capture(to: URL(fileURLWithPath: path).appending(path: "timeline-\(Int(width)).png"))
            }
            let compactWidth = tableView.bounds.width
            try await fixture.press("chat-expand-result")
            try await fixture.settle { tableView.bounds.width > compactWidth }
            try await fixture.settle()
            #expect(tableView.selectedRow == 1)
            if let path = ProcessInfo.processInfo.environment["AIDES_CHAT_TIMELINE_EVIDENCE"] {
                try fixture.capture(to: URL(fileURLWithPath: path).appending(path: "expanded-\(Int(width)).png"))
            }
            try await fixture.press("chat-close-result")
            try await fixture.settle { abs(tableView.bounds.width - compactWidth) < 1 }
            #expect(tableView.selectedRow == 1)
            if ProcessInfo.processInfo.environment["AIDES_CHAT_TIMELINE_LIVE"] != "1" {
                fixture.simulateVisibility(false)
                try await fixture.settle { fixture.find(NSTableView.self).isEmpty }
                fixture.simulateVisibility(true)
                try await fixture.settle { fixture.find(NSTableView.self).contains { $0.numberOfRows == 2 } }
            }
            workspace.state.chats[0].messages[1].presentation = nil
            try await fixture.settle { fixture.find(NSTableView.self).isEmpty }
            workspace.state.chats = [chat]
        }
    }
}
#endif
