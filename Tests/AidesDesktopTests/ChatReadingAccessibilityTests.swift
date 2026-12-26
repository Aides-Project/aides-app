#if DEBUG
import AidesCore
import AppKit
import Testing
@testable import AidesDesktop

@MainActor
struct ChatReadingAccessibilityTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_CHAT_TIMELINE_NATIVE"] == "1"))
    func composingTextSurvivesAResultRefreshAtMaximumFontSizes() async throws {
        let workspace = Workspace(preview: true)
        let model = ModelProfile(name: "Sample", kind: .mock, endpoint: "", model: "sample")
        workspace.state = AppState()
        workspace.state.models = [model]
        var chat = Chat(title: "Review", role: .task)
        chat.modelID = model.id
        let question = Message("May · 五月", role: .user)
        let summary = "Change **−129.50**"
        let code = "let delta = -129.50\n    print(delta)"
        let blocks: [MessageBlock] = [
            .init(id: "body", kind: "markdown", fallback: "Change", text: summary),
            .init(id: "sample", kind: "code", fallback: "Example", text: code,
                  payload: .object(["language": .string("swift")]))
        ]
        let reply = Message("Original", role: .assistant, presentation: .init(blocks: blocks))
        chat.messages = [question, reply]
        workspace.state.chats = [chat]
        let typography = DesktopTypography(ui: DesktopTypography.uiRange.upperBound,
                                           code: DesktopTypography.codeRange.upperBound,
                                           content: DesktopTypography.contentRange.upperBound)
        let width = 820 - 52 - 1 - ChatSidebarSize(windowWidth: 820).maximum
        let fixture = ChatTimelineFixture(workspace: workspace, chat: chat, width: width, height: 522,
                                          dark: true, type: typography)
        defer { fixture.window.close() }
        try await fixture.settle { fixture.find(ComposerTextView.self).first?.isEditable == true }
        let input = try #require(fixture.find(ComposerTextView.self).first)
        #expect(input.font?.pointSize == typography.contentSize)
        #expect(fixture.window.makeFirstResponder(input))
        let automatic = NSRange(location: NSNotFound, length: 0)
        input.setMarkedText("pin", selectedRange: NSRange(location: 3, length: 0), replacementRange: automatic)
        workspace.state.chats[0].messages[1].presentation = .init(revision: 2, blocks: blocks)
        try await fixture.settle()
        #expect(input.hasMarkedText())
        #expect(fixture.window.firstResponder === input)
        input.insertText("拼", replacementRange: automatic)
        try await fixture.settle()
        #expect(!input.hasMarkedText())
        #expect(input.string == "拼")
        #expect(workspace.state.chats[0].messages.count == 2)
        #expect(ChatReplyCopy.text(for: workspace.state.chats[0].messages[1]) == summary + "\n\n" + code)
    }
}
#endif
