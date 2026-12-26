import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ChatSelectionBlockTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_SELECTION_NATIVE"] == "1"))
    func richReplySelectionPreservesOnlyAuthorizedHandoffs() async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 350, height: 240),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let workspace = Workspace(preview: true)
        workspace.deviceID = UUID()
        workspace.isConnected = true
        let grant = SelectionGrantTests.Fixture()
        await grant.client.refresh()
        let context = SelectionContext(workspace: workspace, workspaceID: grant.workspace, client: grant.client,
                                       ask: { _ in Issue.record("No implicit attachment") }, active: { true })
        let presentation = MessagePresentation(blocks: [
            .init(id: "a", kind: "markdown", fallback: "A", text: "Before **选词** after"),
            .init(id: "b", kind: "citation", fallback: "View source", payload: .object(["key": .string("R1")]))
        ])
        let message = Message("Reply", role: .assistant, presentation: presentation)
        var chat = Chat(title: "Sample", role: .task)
        chat.messages = [message]
        let root = ChatMessageBlocks(workspace: workspace, chat: chat, message: message, presentation: presentation)
            .frame(width: 310)
            .environment(\.selectionContext, context)
        let view = NSHostingView(rootView: root)
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(120))
        view.layoutSubtreeIfNeeded()
        func field(in node: NSView) -> SelectionTextView? {
            if let text = node as? SelectionTextView, text.string.contains("选词") { return text }
            for child in node.subviews {
                if let text = field(in: child) { return text }
            }
            return nil
        }
        let text = try #require(field(in: view))
        text.setSelectedRange((text.string as NSString).range(of: "选词"))
        #expect(SelectionMenu.excerpt(text)?.text == "选词")
        let menu = try #require(text.actions?.menu(nil, in: text))
        let items = menu.items.compactMap { $0.identifier?.rawValue }
        #expect(menu.items.contains { $0.action == #selector(NSText.copy(_:)) })
        #expect(items.contains("aides.selection.ask"))
        #expect(items.contains("aides.selection.lookup"))
        #expect(items.contains("aides.selection.card"))
        #expect(!items.contains("aides.selection.translate"))
        grant.client.invalidate()
        let revoked = try #require(text.actions?.menu(nil, in: text))
        #expect(!revoked.items.contains { $0.identifier?.rawValue == "aides.selection.card" })
        #expect(grant.requests.isEmpty)
    }
}
