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
        try await fixture.settle {
            abs((scroll.documentView?.bounds.height ?? 0) - scroll.contentView.bounds.maxY) < 2
        }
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

    @Test func tablePlaceholderTracksRowCapAndReadingFontBeforeMount() {
        let row = ComponentJSON.array([.number(1)])
        func estimate(_ count: Int, size: Int = 16) -> CGFloat {
            let payload: ComponentJSON = .object(["rows": .array(Array(repeating: row, count: count))])
            let block = MessageBlock(id: "data", kind: "table", fallback: "Data", payload: payload)
            return ChatBlockKind.table.estimatedHeight(for: block, typography: DesktopTypography(content: size))
        }
        #expect(abs(estimate(5_000) - 420) <= 4)
        #expect(estimate(7) == estimate(5_000))
        #expect(estimate(1) < estimate(7))
        #expect(estimate(7, size: 28) > estimate(7))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TIMELINE_SCALE"] == "1"))
    func offscreenTablesReleaseTheirViewsAndSupportScrollingToTheFinalRow() async throws {
        let workspace = Workspace(preview: true)
        workspace.state = AppState()
        var chat = Chat(title: "Large inline tables", role: .task)
        let values: [ComponentJSON] = (0..<5_000).map { index in
            .array([.number(Double(index)), .number(Double(index % 20))])
        }
        let table = ComponentJSON.object([
            "columns": .array([.string("Index"), .string("Value")]), "rows": .array(values)
        ])
        let block = MessageBlock(id: "data", kind: "table", fallback: "Recorded rows", payload: table)
        let answer = Message("Rows", role: .assistant, presentation: .init(blocks: [block]))
        let retained = try #require(answer.presentation?.blocks.first?.payload)
        let parsed = try #require(ChatTable(retained))
        try #require(parsed.rows.count == 5_000)
        for index in 0..<50 {
            let response = Message("Rows", role: .assistant, presentation: answer.presentation)
            chat.messages += [Message("Show table \(index)", role: .user), response]
        }
        workspace.state.chats = [chat]
        let fixture = ChatTimelineFixture(workspace: workspace, chat: chat, width: 720, height: 740)
        defer { fixture.window.close() }
        func tables() -> [NSTableView] { fixture.find(NSTableView.self).filter { $0.numberOfRows == 5_000 } }
        do {
            try await fixture.settle { !tables().isEmpty }
        } catch {
            let scrolls = fixture.find(NSScrollView.self).map { view in
                [view.contentView.bounds.minY, view.contentView.bounds.height, view.documentView?.bounds.height ?? 0]
            }
            let counts = fixture.find(NSTableView.self).map(\.numberOfRows)
            let slots = fixture.find(MonitorWindowVisibility.Observer.self).count
            let fallback = fixture.find(SelectionTextView.self).filter { $0.string == block.fallback }.count
            Issue.record("Table slots \(slots), fallback \(fallback), row counts \(counts), scroll geometry \(scrolls)")
            throw error
        }
        try await fixture.settle()
        #expect(tables().count <= 4)
        let shown = try #require(tables().last)
        shown.scrollRowToVisible(4_999)
        shown.selectRowIndexes([4_999], byExtendingSelection: false)
        try await fixture.settle()
        #expect(shown.selectedRow == 4_999)
        #expect(shown.rows(in: shown.visibleRect).length < 100)
        #expect(NSMaxRange(shown.rows(in: shown.visibleRect)) == 5_000)
        if ProcessInfo.processInfo.environment["AIDES_CHAT_TIMELINE_LIVE"] != "1" {
            fixture.simulateVisibility(false)
            try await fixture.settle { tables().isEmpty }
            fixture.simulateVisibility(true)
            try await fixture.settle { !tables().isEmpty }
        }
        #expect(workspace.state.metrics.requests == 0)
    }
}
#endif
