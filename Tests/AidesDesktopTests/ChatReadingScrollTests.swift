#if DEBUG
import AidesCore
import AppKit
import Testing
@testable import AidesDesktop

@MainActor
struct ChatReadingScrollTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_READING_WINDOWS"] != nil),
          arguments: [false, true])
    func mixedReplyStaysScrolledWhenAttachmentsResize(wheel: Bool) async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_READING_REPLAY"])
        let peer = try ReadingReplayPeer(root: URL(fileURLWithPath: path).appending(path: "zh"))
        try await peer.withWorkspace { workspace in
            let view = ChatTimelineFixture(workspace: workspace, chat: peer.chat, width: 820, height: 820,
                                           type: .init(ui: 14, content: 16))
            defer { view.window.close() }
            try await view.waitForElement { $0.accessibilityIdentifier?() == "chat-file-open" }
            let scroll = try await transcript(in: view)
            let start = scroll.contentView.bounds.minY
            if wheel {
                for _ in 0..<32 {
                    if scroll.contentView.bounds.minY < 1 { break }
                    let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                                     wheel1: 220, wheel2: 0, wheel3: 0))
                    scroll.scrollWheel(with: try #require(NSEvent(cgEvent: event)))
                    try await view.settle()
                }
            } else {
                scroll.contentView.scroll(to: .zero)
                scroll.reflectScrolledClipView(scroll.contentView)
            }
            try await view.waitForElement { $0.accessibilityIdentifier?() == "chat-gallery-retained" }
            try await Task.sleep(for: .milliseconds(400))
            #expect(scroll.contentView.bounds.minY < start - 500)
            #expect(peer.reads["canvas-start"] == nil && peer.reads["commands-display"] == nil)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TIMELINE_SCALE"] == "1"))
    func readAboveChangingTailThenReturnToLatest() async throws {
        let workspace = Workspace(preview: true)
        workspace.state = AppState()
        var chat = Chat(title: "Reading position", role: .task)
        let id = UUID()
        var text = (0..<36).map { "Line \($0)" }.joined(separator: "\n\n")
        chat.messages = [Message("Read", role: .user), Message(text, role: .assistant, id: id)]
        workspace.state.chats = [chat]
        let view = ChatTimelineFixture(workspace: workspace, chat: chat, width: 820, height: 820)
        defer { view.window.close() }
        let scroll = try await transcript(in: view)
        let clip = scroll.contentView
        clip.scroll(to: .init(x: 0, y: 240))
        scroll.reflectScrolledClipView(clip)
        try await view.settle { abs(clip.bounds.minY - 240) < 2 }
        for index in 36..<40 {
            text += "\n\nLine \(index)"
            workspace.state.chats[0].messages[1] = Message(text, role: .assistant, id: id)
            try await view.settle()
        }
        workspace.state.chats[0].messages.append(Message("New reply", role: .assistant))
        try await view.settle()
        #expect(abs(clip.bounds.minY - 240) < 2)

        let bottom = try #require(scroll.documentView?.bounds.maxY)
        clip.scroll(to: .init(x: 0, y: bottom - clip.bounds.height))
        scroll.reflectScrolledClipView(clip)
        // Lazy rows can replace the height estimate during the jump.
        // Check the visible reply and the live bottom together.
        func atEnd(_ reply: String) -> Bool {
            guard let document = scroll.documentView,
                  abs(document.bounds.maxY - clip.bounds.maxY) < 2 else { return false }
            return view.find(SelectionTextView.self).contains {
                $0.string == reply && $0.convert($0.bounds, to: clip).intersects(clip.bounds)
            }
        }
        try await view.settle { atEnd("New reply") }
        workspace.state.chats[0].messages.append(Message("Following again", role: .assistant))
        try await view.settle { atEnd("Following again") }
        #expect(workspace.state.metrics.requests == 0)
    }

    private func transcript(in view: ChatTimelineFixture) async throws -> NSScrollView {
        try await view.settle()
        let scroll = try #require(view.find(NSScrollView.self).max {
            ($0.documentView?.bounds.height ?? 0) < ($1.documentView?.bounds.height ?? 0)
        })
        try await view.settle {
            scroll.contentView.bounds.minY > 500 &&
                abs((scroll.documentView?.bounds.maxY ?? 0) - scroll.contentView.bounds.maxY) < 2
        }
        return scroll
    }
}
#endif
