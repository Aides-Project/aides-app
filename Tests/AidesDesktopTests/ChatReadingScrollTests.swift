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
