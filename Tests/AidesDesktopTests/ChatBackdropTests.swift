#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_MODAL_BACKDROP"] == "1"))
@MainActor
struct ChatBackdropTests {
    private final class State: ObservableObject {
        @Published var shown = false
        @Published var approval = false
        @Published var busy = false
        @Published var draft = ""
        var dismissed = 0
        var actions = 0
    }

    private struct Host<Sheet: View>: View {
        @ObservedObject var state: State
        let sheet: () -> Sheet

        var body: some View {
            Color.clear.frame(width: 1260, height: 870).contentShape(.rect)
                .onTapGesture { state.actions += 1 }
                .sheet(isPresented: $state.shown, onDismiss: { state.dismissed += 1 }, content: sheet)
        }
    }

    private struct Editor: View {
        @ObservedObject var state: State
        let embedded: Bool
        @ViewState private var exit = ChatSheetExit()

        var body: some View {
            if embedded {
                TextField("Name", text: $state.draft)
                    .preference(key: SettingsDraftKey.self, value: !state.draft.isEmpty)
                    .frame(width: 500, height: 300)
                    .chatSheetExit($exit, blocked: state.busy)
            } else {
                ChatEditSheet(title: "Chat", action: "Save", dirty: !state.draft.isEmpty,
                              busy: state.busy, canSubmit: true, submit: { state.actions += 1 }) {
                    TextField("Name", text: $state.draft)
                }
            }
        }
    }

    private struct Nested: View {
        @ObservedObject var state: State
        var body: some View {
            ChatJUnitImportSheet()
                .sheet(isPresented: $state.approval) {
                    ComponentApprovalSheet(source: "Local fixture", summary: "Review one change", detail: nil) { _ in
                        state.actions += 1
                    }.interactiveDismissDisabled()
                }
        }
    }

    private func present<Sheet: View>(_ state: State, @ViewBuilder sheet: @escaping () -> Sheet) async throws -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 10, y: 10, width: 1260, height: 870),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.contentView = NSHostingView(rootView: Host(state: state, sheet: sheet))
        window.orderBack(nil)
        do {
            try await settle()
            state.shown = true
            try await settle()
            try #require(window.attachedSheet != nil)
            return window
        } catch {
            window.close()
            throw error
        }
    }

    private func settle() async throws { try await Task.sleep(for: .milliseconds(500)) }

    private func click(_ window: NSWindow, point: CGPoint = .init(x: 5, y: 5)) async throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            NSApp.sendEvent(event)
        }
        try await settle()
    }

    private func record(_ window: NSWindow, _ name: String) throws {
        guard let path = ProcessInfo.processInfo.environment["AIDES_CHAT_BACKDROP_EVIDENCE"] else { return }
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let view = try #require(window.contentView)
        view.layoutSubtreeIfNeeded()
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        let data = try #require(rep.representation(using: .png, properties: [:]))
        try data.write(to: folder.appendingPathComponent(name + ".png"))
    }

    @Test func chatEntrySheetsCloseOnceWithoutSelectingOrSubmitting() async throws {
        let workspace = Workspace(preview: true)
        let chat = Chat(title: "Weekly summary", role: .task)
        workspace.state.chats = [chat]
        let session = try #require(ChatSession(workspace))
        let model = try #require(workspace.state.chatModels.first)
        let target = try #require(ChatTurnTarget(workspace, chat: chat, model: model))
        let setting = try #require(ChatSettingRequest(.preference, in: workspace))
        let before = workspace.state.settings.preference
        for entry in ["model", "context", "settings", "device"] {
            let state = State()
            let window = try await present(state) {
                switch entry {
                case "model":
                    ChatModelPicker(workspace: workspace, session: session, chat: chat, composition: nil) { _ in
                        state.actions += 1
                    }
                case "context":
                    ChatContextPicker(workspace: workspace, chat: chat, model: model, target: target,
                                      consume: { _ in state.actions += 1 })
                case "settings":
                    ChatSettingsSheet(workspace: workspace, request: setting)
                default:
                    DeviceFilePanel(workspace: workspace, chat: chat)
                }
            }
            defer { window.close() }
            let sheet = try #require(window.attachedSheet)
            try record(sheet, entry)
            try await click(sheet)
            #expect(window.attachedSheet === sheet && state.dismissed == 0)
            try await click(window)
            #expect(!state.shown && state.dismissed == 1 && state.actions == 0)
            #expect(window.attachedSheet == nil)
            #expect(workspace.state.chats.first?.modelID == chat.modelID)
            #expect(workspace.turnSelections[chat.id] == nil && workspace.state.settings.preference == before)
        }
    }

    @Test func junitReaderRespondsOnAllSidesAndShieldsApproval() async throws {
        let state = State()
        let window = try await present(state) { Nested(state: state) }
        defer { window.close() }
        let parent = try #require(window.attachedSheet)
        try record(parent, "junit")
        state.approval = true
        try await settle()
        let approval = try #require(parent.attachedSheet)
        try record(approval, "approval")
        try await click(window)
        #expect(window.attachedSheet === parent && parent.attachedSheet === approval)
        #expect(state.actions == 0 && state.dismissed == 0)
        state.approval = false
        try await settle()
        for (index, point) in [CGPoint(x: 5, y: 430), .init(x: 1255, y: 430),
                               .init(x: 630, y: 5), .init(x: 630, y: 865)].enumerated() {
            if index > 0 { state.shown = true; try await settle() }
            let reader = try #require(window.attachedSheet)
            try await click(reader)
            #expect(window.attachedSheet === reader)
            try await click(window, point: point)
            #expect(window.attachedSheet == nil && state.dismissed == index + 1 && state.actions == 0)
        }
    }

    private final class ParkedTransport: URLProtocol, @unchecked Sendable {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        // Keep the synthetic subscription pending until stopTestPeer().
        // A transport error would invalidate the editor before the click.
        override func startLoading() {
            if request.url?.path.contains("/edit-results") == true {
                Issue.record("A backdrop action reached the project file transport")
            }
        }
        override func stopLoading() {}
    }

    @Test func projectReviewStaysOpenButReceiptClosesWithoutFileActions() async throws {
        let fixture = EditActionFixture()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ParkedTransport.self]
        let transport = URLSession(configuration: config)
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([], session: { .interactive }, permits: { _, _ in false }) }
        defer {
            workspace.stopTestPeer()
            transport.invalidateAndCancel()
        }
        _ = try fixture.open(workspace, transport: transport)
        for reviewing in [true, false] {
            let state = State()
            let results = fixture.result([fixture.item(reviewing ? .pending : .verified)])
            let scope = try #require(EditActionScope(workspace, results: results))
            let panel = EditActionPanel(scope: scope, results: results, review: results.reviews.first)
            let window = try await present(state) {
                ChatProjectEditActionSheet(workspace: workspace, panel: panel,
                    refresh: { state.actions += 1 }, submit: { _ in state.actions += 1 })
                    .frame(width: 700, height: 600)
            }
            defer { window.close() }
            let sheet = try #require(window.attachedSheet)
            try record(sheet, reviewing ? "review" : "receipt")
            try await click(window)
            #expect(state.actions == 0)
            #expect(state.shown == reviewing && state.dismissed == (reviewing ? 0 : 1))
            if reviewing {
                #expect(window.attachedSheet === sheet)
                state.shown = false
                try await settle()
            }
        }
    }

    private func buttons(_ view: NSView) -> [NSButton] {
        if let button = view as? NSButton { return [button] }
        return view.subviews.flatMap { buttons($0) }
    }

    @Test func dirtyOrBusyEditorsWaitForAnExplicitDecision() async throws {
        for embedded in [false, true] {
            let state = State()
            let window = try await present(state) { Editor(state: state, embedded: embedded) }
            defer { window.close() }
            let editor = try #require(window.attachedSheet)
            state.draft = "中文 Draft"
            state.busy = true
            try await settle()
            try await click(window)
            #expect(window.attachedSheet === editor && editor.attachedSheet == nil && state.actions == 0)
            state.busy = false
            try await settle()
            for keep in [true, false] {
                try await click(window)
                let alert = try #require(editor.attachedSheet)
                try await click(window)
                #expect(editor.attachedSheet === alert && state.shown && state.actions == 0)
                let content = try #require(alert.contentView)
                let title = keep ? L10n.text("Keep editing") : L10n.text("Discard changes")
                let button = try #require(buttons(content).first { $0.title == title })
                button.performClick(nil)
                try await settle()
                if keep {
                    #expect(window.attachedSheet === editor && state.dismissed == 0 && editor.attachedSheet == nil)
                    #expect(state.draft == "中文 Draft")
                }
            }
            #expect(!state.shown && state.dismissed == 1 && state.actions == 0)
        }
    }
}
#endif
