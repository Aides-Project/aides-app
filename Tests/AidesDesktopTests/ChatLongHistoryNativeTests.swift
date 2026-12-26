#if DEBUG
import AidesCore
import AppKit
import Testing
@testable import AidesDesktop

@MainActor
struct ChatLongHistoryNativeTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TIMELINE_SCALE"] == "1"))
    func pageLargeReplyAndKeepReadingWhenTheTailChanges() async throws {
        let workspace = Workspace(preview: true)
        workspace.state = AppState()
        var chat = Chat(title: "Timeline scale", role: .task)
        chat.messages = (0..<500).flatMap { index in
            [Message("Sample \(index)", role: .user), Message("Answer **\(index)**", role: .assistant)]
        }
        let table = "| Day | Rate |\n| --- | --- |\n" +
            (1...500).map { "| day-\($0) | \($0) |" }.joined(separator: "\n")
        let block = MessageBlock(id: "report", kind: "markdown", fallback: "Rates", text: table)
        let answer = Message("Rates", role: .assistant, presentation: .init(blocks: [block]))
        chat.messages += [Message("Show rates", role: .user), answer]
        workspace.state.chats = [chat]
        let selection = SelectionContext(workspace: workspace, workspaceID: nil, client: nil, ask: nil, active: { true })
        let fixture = ChatTimelineFixture(workspace: workspace, chat: chat, width: 600, height: 940,
                                          selection: selection)
        defer { fixture.window.close() }
        func texts() -> [String] { fixture.find(SelectionTextView.self).map(\.string) }
        try await fixture.settle { texts().contains("day-1") }
        #expect(texts().count < 80)
        #expect(!texts().contains("day-500"))
        #expect(ChatReplyCopy.text(for: answer) == table)
        let first = try #require(fixture.find(SelectionTextView.self).first { $0.string == "day-1" })
        first.setSelectedRange(NSRange(location: 0, length: 3))
        #expect(first.selectedRange().length == 3)
        try await fixture.press("chat-markdown-next")
        try await fixture.settle { texts().contains("day-13") && !texts().contains("day-1") }
        try await fixture.press("chat-markdown-previous")
        try await fixture.settle { texts().contains("day-1") }

        let scroll = try #require(fixture.find(NSScrollView.self).max {
            ($0.documentView?.bounds.height ?? 0) < ($1.documentView?.bounds.height ?? 0)
        })
        let initial = scroll.contentView.bounds.minY
        for _ in 0..<12 {
            let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                             wheel1: 160, wheel2: 0, wheel3: 0))
            scroll.scrollWheel(with: try #require(NSEvent(cgEvent: event)))
            try await fixture.settle()
        }
        try await fixture.settle { !texts().contains("day-1") }
        let position = scroll.contentView.bounds.minY
        #expect(position < initial - 1_000)
        let visible = Set(texts())
        workspace.state.chats[0].messages.append(Message("Updated", role: .assistant))
        try await Task.sleep(for: .milliseconds(250))
        try await fixture.settle()
        #expect(abs(scroll.contentView.bounds.minY - position) < 2)
        #expect(!visible.isDisjoint(with: texts()))
        #expect(!texts().contains("Updated"))
        #expect(workspace.state.metrics.requests == 0)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TIMELINE_SCALE"] == "1"))
    func longCodeDoesNotDisplaceTheEndOfLegacyHistory() async throws {
        let workspace = Workspace(preview: true)
        workspace.state = AppState()
        var chat = Chat(title: "Imported Markdown", role: .task)
        let source = "Markdown **bold**\n\n```json\n{\"kind\":\"canvas\",\"code\":\"SCENARIO-ONLY\"}\n```\n\n```swift\n" +
            String(repeating: "let number = 42 // 历史代码\n", count: 2_400) + "```"
        let tail = "Private Drive reply expired. Select Google Drive again to review the current file."
        chat.messages = [Message("历史消息 · 示例文本", role: .user), Message(source, role: .assistant),
                         Message("Private mail reply expired. Request it again to review the current message.", role: .assistant),
                         Message("Private log reply expired. Select a log line again.", role: .assistant),
                         Message(tail, role: .assistant)]
        workspace.state.chats = [chat]
        let selection = SelectionContext(workspace: workspace, workspaceID: nil, client: nil, ask: nil, active: { true })
        let fixture = ChatTimelineFixture(workspace: workspace, chat: chat, width: 820, height: 870,
                                          selection: selection)
        defer { fixture.window.close() }
        try await Task.sleep(for: .milliseconds(1_500))
        try await fixture.settle()
        if let path = ProcessInfo.processInfo.environment["AIDES_TIMELINE_SCALE_EVIDENCE"] {
            try fixture.capture(to: URL(fileURLWithPath: path).appending(path: "long-code.png"))
        }
        let regions = fixture.find(SelectionTextView.self)
        #expect(regions.contains { $0.string == tail && !$0.visibleRect.isEmpty })
        #expect(regions.contains { $0.string.split(separator: "\n").count == 2_400 })
        let code = try #require(fixture.find(NSScrollView.self).first {
            ($0.documentView?.bounds.height ?? 0) > 20_000 && $0.bounds.width > 500 && $0.bounds.height < 500
        })
        let start = code.contentView.bounds.minY
        let wheel = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                         wheel1: -220, wheel2: 0, wheel3: 0))
        code.scrollWheel(with: try #require(NSEvent(cgEvent: wheel)))
        try await fixture.settle { code.contentView.bounds.minY > start }
        #expect(regions.contains { $0.string == tail && !$0.visibleRect.isEmpty })
        #expect(ChatReplyCopy.text(for: chat.messages[1]) == source)
    }
}
#endif
