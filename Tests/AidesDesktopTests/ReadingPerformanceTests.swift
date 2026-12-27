#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// Run in a fresh process with AIDES_READING_PERFORMANCE=1 and this suite
/// alone. macOS reports a high-water mark for the whole test process.
/// Use the same inputs on both revisions. Timing is diagnostic, not a CI gate.
@MainActor
struct ReadingPerformanceTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_READING_PERFORMANCE"] == "1"))
    func compareReadingWorkloads() async throws {
        try record("start", [])
        try await timeline()
        try graph()
        try diff()
    }

    private func elapsed(_ start: ContinuousClock.Instant) -> Double {
        let time = start.duration(to: .now).components
        return Double(time.seconds) * 1_000 + Double(time.attoseconds) / 1e15
    }

    private func record(_ name: String, _ samples: [Double]) throws {
        var usage = rusage()
        try #require(getrusage(RUSAGE_SELF, &usage) == 0)
        let values = samples.map { String(format: "%.3f", $0) }.joined(separator: ",")
        print("READING_PERF \(name) peak_bytes=\(usage.ru_maxrss) samples_ms=\(values)")
    }

    private func timeline() async throws {
        let workspace = Workspace(preview: true)
        workspace.state = AppState()
        let selection = SelectionContext(workspace: workspace, workspaceID: nil, client: nil, ask: nil, active: { true })
        var chat = Chat(title: "Reading", role: .task)
        let text = (1...384).map { "Reading \($0) · 阅读记录 **280** minutes, 40 minutes per day." }
            .joined(separator: "\n\n")
        chat.messages = [Message("Weekly notes", role: .user), Message(text, role: .assistant)]
        let alternatives = (0..<3).map { index in
            var page = Chat(title: "Report \(index)", role: .task)
            page.messages = [Message("Weekly report", role: .user),
                             Message("## Report \(index)\n\nReading marker \(index)", role: .assistant)]
            return page
        }
        workspace.state.chats = [chat] + alternatives
        let start = ContinuousClock.now
        let fixture = ChatTimelineFixture(workspace: workspace, chat: chat, selection: selection)
        defer { fixture.window.close() }
        func visible(_ root: NSView, _ prefix: String) -> Bool {
            if let text = root as? SelectionTextView, !text.visibleRect.isEmpty, text.string.hasPrefix(prefix) {
                return true
            }
            return root.subviews.contains { visible($0, prefix) }
        }
        func wait(_ root: NSView, _ prefix: String) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(6))
            repeat {
                try await Task.sleep(for: .milliseconds(5))
                root.layoutSubtreeIfNeeded()
                if visible(root, prefix) { return }
            } while ContinuousClock.now < deadline
            try #require(visible(root, prefix), "Expected visible text for \(prefix)")
        }
        try await wait(fixture.host, "Reading ")
        try record("firstText", [elapsed(start)])
        let scroll = try #require(fixture.find(NSScrollView.self).max {
            ($0.documentView?.bounds.height ?? 0) < ($1.documentView?.bounds.height ?? 0)
        })
        try await fixture.settle {
            (scroll.documentView?.bounds.height ?? 0) > 5_000 && visible(fixture.host, "Reading 384")
        }
        let bottom = scroll.contentView.bounds.minY
        var frames: [Double] = []
        for _ in 0..<36 {
            let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                             wheel1: 120, wheel2: 0, wheel3: 0))
            let wheel = try #require(NSEvent(cgEvent: event))
            let tick = ContinuousClock.now
            scroll.scrollWheel(with: wheel)
            fixture.host.layoutSubtreeIfNeeded()
            frames.append(elapsed(tick))
            try await Task.sleep(for: .milliseconds(16))
        }
        try record("wheelLayout", frames)
        try await fixture.settle { visible(fixture.host, "Reading ") && !visible(fixture.host, "Reading 384") }
        #expect(bottom - scroll.contentView.bounds.minY > 1_000)

        // Keep the native window and hosting view. Change ChatView identity
        // on each navigation and check for late content from stale tasks.
        func reader(_ page: Chat) -> some View {
            ChatView(workspace: workspace, chat: page, draft: .constant(""), draftAttachments: .constant([]),
                     composition: nil)
                .id(page.id)
                .environment(\.selectionContext, selection)
                .frame(width: 860, height: 740)
        }
        let host = NSHostingView(rootView: reader(alternatives[0]))
        fixture.window.contentView = host
        try await wait(host, "Reading marker 0")
        var switches: [Double] = []
        for i in 1...15 {
            let tick = ContinuousClock.now
            host.rootView = reader(alternatives[i % 3])
            try await wait(host, "Reading marker \(i % 3)")
            switches.append(elapsed(tick))
            #expect(!visible(host, "Reading marker \((i - 1) % 3)"))
        }
        try record("switchText", switches)
        #expect(workspace.state.metrics.requests == 0)
    }

    private func graph() throws {
        var lines = ["flowchart TD"]
        for i in 0..<32 {
            lines.append("N\(i)[记录 \(i)] -->|next| N\(i + 1)")
            if i < 30 { lines.append("N\(i) -.-> N\(i + 3)") }
        }
        let source = lines.joined(separator: "\n")
        var samples: [Double] = []
        for _ in 0..<10 {
            let start = ContinuousClock.now
            let layout = try MermaidLayout(MermaidDiagram.parse(source))
            samples.append(elapsed(start))
            #expect(layout.nodes.count == 33 && layout.links.count >= 62)
            #expect(layout.size.width.isFinite && layout.size.height.isFinite)
        }
        try record("graphLayout", samples)
    }

    private func diff() throws {
        let count = 65_536
        let before = String(repeating: "old report line\n", count: count)
        let after = String(repeating: "new report line\n", count: count)
        var samples: [Double] = []
        for _ in 0..<3 {
            let start = ContinuousClock.now
            let diff = ProjectLineDiff(before: before, after: after)
            samples.append(elapsed(start))
            #expect(diff.added == count && diff.removed == count)
            #expect(diff.rows.count == count * 2)
        }
        try record("fullReviewDiff", samples)

        // Chat reads bounded pages of verified results. The full-file
        // projection above is still used for legacy proposal review.
        let file = UUID()
        var first: [Double] = []
        var next: [Double] = []
        for _ in 0..<3 {
            let start = ContinuousClock.now
            let page = try ProjectLineDiff.page(before: before, after: after, file: file, revision: 1, offset: 0)
            first.append(elapsed(start))
            let cursor = try #require(page.next)
            let resume = ContinuousClock.now
            let more = try ProjectLineDiff.page(before: before, after: after, file: file, revision: 1, offset: cursor)
            next.append(elapsed(resume))
            #expect(page.rows.count == 512 && more.rows.count == 512)
            #expect(page.rows.first?.old == 1 && page.rows.last?.old == 512)
            #expect(more.rows.first?.old == 513 && more.rows.last?.old == 1024)
            #expect(more.rows.first?.id == cursor)
        }
        try record("firstDiffPage", first)
        try record("nextDiffPage", next)
    }
}
#endif
