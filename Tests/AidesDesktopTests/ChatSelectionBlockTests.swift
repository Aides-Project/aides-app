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

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_SELECTION_NATIVE"] == "1"))
    func continuousSelectionFollowsReadingOrderAndCodeWrapsWithoutRewriting() async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 320, height: 560),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let source = "\tlet x = " + String(repeating: "ab", count: 42) + "\r\n\r\n"
        let body = VStack(alignment: .leading) {
            ChatMarkdownView(source: "First\n\n中文\n\nThird")
            ChatCodeView(source: source, syntax: .swift, streaming: false)
        }
        .chatSelectionGroup(UUID())
        .frame(width: 260)
        .environment(\.desktopTypography, DesktopTypography(ui: 15, code: 22, content: 16))
        .environment(\.selectionContext, SelectionContext(workspace: Workspace(preview: true), workspaceID: nil,
                                                       client: nil, ask: nil, active: { true }))
        let root = NSHostingView(rootView: body)
        window.contentView = root
        for _ in 0..<5 {
            root.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(60))
        }
        func fields(_ view: NSView) -> [SelectionTextView] {
            if let text = view as? SelectionTextView { return [text] }
            return view.subviews.flatMap { fields($0) }
        }
        let views = fields(root)
        let first = try #require(views.first { $0.string == "First" })
        let middle = try #require(views.first { $0.string == "中文" })
        let last = try #require(views.first { $0.string == "Third" })
        let code = try #require(views.first { $0.string.utf8.elementsEqual(source.utf8) })
        #expect(code.bounds.width < 260 && code.bounds.height > 120)
        #expect(code.paragraphs == nil)
        #expect((code.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.pointSize == 22)
        let group = try #require(first.paragraphs)
        group.select(from: first, offset: 1, through: last, end: 4)
        #expect(group.text(in: window) == "irst\n\n中文\n\nThir")
        group.select(from: last, offset: 4, through: first, end: 1)
        #expect(group.text(in: window) == "irst\n\n中文\n\nThir")
        middle.canCopy = { false }
        #expect(group.text(in: window) == nil)
        group.clear()
        #expect(first.selectedRange().length == 0)
        #expect(last.selectedRange().length == 0)
    }
}
