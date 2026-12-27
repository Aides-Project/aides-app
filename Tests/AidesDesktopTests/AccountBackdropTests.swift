#if DEBUG
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_MODAL_BACKDROP"] == "1"))
@MainActor
struct AccountBackdropTests {
    private final class State: ObservableObject {
        @Published var parent = false
        @Published var child = false
        @Published var busy = false
        @Published var draft = ""
        @Published var pending = false
        var inlineAttempts = 0
        var parentAttempts = 0
        var requests = 0
        var dismissed = 0
        var changes = 0
    }

    private struct EditorFixture: View {
        @ObservedObject var state: State

        var body: some View {
            Text("Workspace").frame(width: 800, height: 660)
                .sheet(isPresented: $state.parent) {
                    Text("Inline editor").frame(width: 480, height: 400)
                        .accountEditorExit(inline: true, blocked: false, dirty: false) { state.inlineAttempts += 1 }
                        .modalBackdropDismiss { state.parentAttempts += 1 }
                        .sheet(isPresented: $state.child, onDismiss: { state.dismissed += 1 }) {
                            TextField("Name", text: $state.draft).frame(width: 320, height: 220)
                                .accountEditorExit(blocked: state.busy || state.pending, dirty: !state.draft.isEmpty) {
                                    state.requests += 1
                                    if state.draft.isEmpty { state.child = false }
                                    else { state.pending = true }
                                }
                                .alert("Discard?", isPresented: $state.pending) {
                                    Button("Keep", role: .cancel) {}
                                    Button("Discard", role: .destructive) { state.changes += 1 }
                                }
                        }
                }
        }
    }

    private func clickMargin(_ window: NSWindow) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: 12, y: 12),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            NSApp.sendEvent(event)
        }
    }

    private func settle() async throws {
        try await Task.sleep(for: .milliseconds(500))
    }

    @Test func embeddedEditorDoesNotCaptureParentOrBypassChildGuard() async throws {
        _ = NSApplication.shared
        let state = State()
        let window = NSWindow(contentRect: NSRect(x: 10, y: 60, width: 800, height: 660),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.contentView = NSHostingView(rootView: EditorFixture(state: state))
        window.orderBack(nil)
        defer { window.close() }
        try await settle()
        state.parent = true
        try await settle()
        let parent = try #require(window.attachedSheet)
        state.child = true
        state.busy = true
        try await settle()
        let editor = try #require(parent.attachedSheet)
        try clickMargin(parent)
        #expect(state.requests == 0 && state.parentAttempts == 0)
        state.busy = false
        state.draft = "未保存"
        try await settle()
        try clickMargin(window)
        try await settle()
        try #require(state.pending && state.requests == 1)
        try clickMargin(parent)
        try clickMargin(window)
        #expect(state.pending && state.changes == 0 && state.requests == 1)
        #expect(state.draft == "未保存" && parent.attachedSheet === editor)
        state.pending = false
        state.draft = ""
        try await settle()
        try clickMargin(parent)
        try await settle()
        #expect(state.dismissed == 1 && state.requests == 2 && !state.child)
        #expect(state.parent && state.parentAttempts == 0 && parent.attachedSheet == nil)
        try clickMargin(window)
        #expect(state.inlineAttempts == 0 && state.parentAttempts == 1 && state.changes == 0)
    }
}
#endif

#if DEBUG
import AidesCore

extension AccountBackdropTests {
    private struct AccountFixture: View {
        @ObservedObject var state: State
        let request: AccountRetirementRequest
        let client: ComponentClient

        var body: some View {
            Text("Accounts").frame(width: 800, height: 700)
                .sheet(isPresented: $state.parent, onDismiss: { state.dismissed += 1 }) {
                    let id = request.directory.workspaceID
                    AccountMetadataEditor(client: client, initial: AccountMetadataDraft(request.account,
                        workspace: id, revision: request.directory.revision), currentWorkspace: { id }) {
                        state.changes += 1
                    }
                }
                .sheet(isPresented: $state.child, onDismiss: { state.dismissed += 1 }) {
                    AccountReviewSheet(request: request, client: client) { _ in state.changes += 1 }
                }
        }
    }

    @Test func metadataAndFailedPreviewCloseButFinalRemovalRequiresAction() async throws {
        _ = NSApplication.shared
        let state = State()
        let id = UUID()
        let row = AccountConnectionSummary(id: UUID(), installation: UUID(), component: "Mail", entry: "inbox",
            declaration: "inbox", method: "oauth", name: "Test", scopes: ["mail"], owner: nil,
            paused: false, status: .active, bindings: [])
        let account = WorkspaceAccountSummary(id: UUID(), provider: "Example", name: "示例", paused: false,
            category: nil, expectedExpiry: nil, reminderEnabled: false, connections: [row])
        let directory = WorkspaceAccountDirectory(workspaceID: id, revision: 1, accounts: [account])
        let request = AccountRetirementRequest(directory: directory, account: account, target: .all, remove: true)
        var previews = 0
        let client = ComponentClient(area: nil) { fields in
            switch fields["action"] {
            case .string("catalog"):
                return .object(["workspaceID": .string(id.uuidString), "revision": .number(1), "installations": .array([])])
            case .string("accountImpact"):
                previews += 1
                if previews == 1 { throw ServerError.invalidResponse }
                return .object([
                    "preview": .string(UUID().uuidString), "connections": .number(1), "components": .array([.string("Mail")]),
                    "areas": .array([]), "bindings": .number(1), "plans": .number(0), "drafts": .number(0),
                    "remoteReferences": .number(0), "submissions": .number(0), "reviews": .number(0),
                    "checkpoints": .number(0), "resourceSelections": .number(1), "oauth": .number(1), "manual": .number(0)])
            default:
                state.changes += 1
                throw ServerError.invalidResponse
            }
        }
        await client.refresh()
        let window = NSWindow(contentRect: NSRect(x: 10, y: 10, width: 800, height: 700),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.contentView = NSHostingView(rootView: AccountFixture(state: state, request: request, client: client))
        window.orderBack(nil)
        defer { window.close() }
        try await settle()
        state.parent = true
        try await settle()
        try #require(window.attachedSheet != nil)
        try clickMargin(window)
        try await settle()
        #expect(state.dismissed == 1 && !state.parent && window.attachedSheet == nil)
        state.child = true
        try await settle()
        try #require(previews == 1 && window.attachedSheet != nil)
        try clickMargin(window)
        try await settle()
        #expect(state.dismissed == 2 && !state.child && window.attachedSheet == nil)
        state.child = true
        try await settle()
        let decision = try #require(window.attachedSheet)
        try clickMargin(window)
        try await settle()
        #expect(state.child && window.attachedSheet === decision)
        #expect(previews == 2 && state.dismissed == 2 && state.changes == 0)
        state.child = false
        try await settle()
    }
}
#endif
