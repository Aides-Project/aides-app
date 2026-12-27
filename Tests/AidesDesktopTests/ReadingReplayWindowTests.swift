#if DEBUG
import AidesCore
import AppKit
import Testing
@testable import AidesDesktop

/// Run immediately after ReadingIntegratedTests, in a separate invocation.
/// This is a native replay of real wire DTOs, not a live paired session.
/// Never fabricate a missing reply block, extend a lease or run a mutation.
@MainActor
struct ReadingReplayWindowTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_READING_WINDOWS"] != nil))
    func readMixedHistoryAndInvalidateOneCover() async throws {
        try await withChatSheetRunLoop { try await replayBothLanguages() }
    }

    private func replayBothLanguages() async throws {
        let env = ProcessInfo.processInfo.environment
        let input = URL(fileURLWithPath: try #require(env["AIDES_READING_REPLAY"]), isDirectory: true)
        let output = URL(fileURLWithPath: try #require(env["AIDES_READING_WINDOWS"]), isDirectory: true)
        try #require(FileManager.default.contentsOfDirectory(atPath: output.path).isEmpty)
        for language in ["zh", "en"] {
            let peer = try ReadingReplayPeer(root: input.appending(path: language))
            let directory = output.appending(path: language)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            let requested: AppLanguage = language == "zh" ? .simplifiedChinese : .english
            try await ReadingBaselineWindowTests.withLanguage(requested) {
                try #require(DesktopLocalization.shared.language == requested)
                try await peer.withWorkspace { workspace in
                    try await tour(peer, workspace: workspace, directory: directory)
                }
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_READING_WINDOWS"] != nil))
    func jumpFromLatestToQuestion() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_READING_REPLAY"])
        let peer = try ReadingReplayPeer(root: URL(fileURLWithPath: path).appending(path: "zh"))
        try await peer.withWorkspace { workspace in
            let fixture = ChatTimelineFixture(workspace: workspace, chat: peer.chat, width: 820, height: 820,
                                              type: .init(ui: 14, content: 16))
            defer { fixture.window.close() }
            try await fixture.waitForElement { $0.accessibilityIdentifier?() == "chat-file-open" }
            let scroll = try #require(fixture.find(NSScrollView.self).max {
                ($0.documentView?.bounds.height ?? 0) < ($1.documentView?.bounds.height ?? 0)
            })
            try await fixture.settle {
                abs((scroll.documentView?.bounds.height ?? 0) - scroll.contentView.bounds.maxY) < 2
            }
            let start = scroll.contentView.bounds.minY
            try await fixture.waitForElement {
                $0.accessibilityIdentifier?() == "chat-timeline-rail" && $0.accessibilityPerformDecrement?() == true
            }
            try await fixture.settle { scroll.contentView.bounds.minY < start - 500 }
            try await fixture.waitForElement { $0.accessibilityIdentifier?() == "chat-gallery-retained" }
            try await Task.sleep(for: .milliseconds(350))
            #expect(scroll.contentView.bounds.minY < start - 500)
            #expect(peer.reads["canvas-start"] == nil && peer.reads["commands-display"] == nil)
        }
    }

    private func tour(_ peer: ReadingReplayPeer, workspace: Workspace, directory: URL) async throws {
        let blocks = try #require(peer.reply.presentation?.blocks)
        let inline = Set(blocks.compactMap { ChatBlockKind(rawValue: $0.kind) })
        let host: Set<ChatBlockKind> = [.plan, .agents, .command, .tests, .diff]
        try #require(inline.isDisjoint(with: host) && inline.union(host) == Set(ChatBlockKind.allCases))
        let text = ChatReplyCopy.text(for: peer.reply)
        for kind in ["math", "code", "mermaid"] {
            let source = try #require(blocks.first(where: { $0.kind == kind })?.text)
            #expect(text.contains(source))
        }
        #expect(text.contains("280") && text.contains("110") && text.contains("40"))
        #expect(!text.contains(peer.reply.id.uuidString) && !text.contains("reading-test-01"))
        let visible = EditReading(peer.edits.files)
        try #require(visible.active == 7 && visible.totals == .init(added: 29, removed: 4))
        let selection = SelectionContext(workspace: workspace, workspaceID: workspace.currentWorkspaceID,
                                         client: nil, ask: nil, active: { true })
        // A single tall viewport keeps the cross-block controls mounted
        // together. Ordinary height scrolling is tested on reopening below.
        let fixture = ChatTimelineFixture(workspace: workspace, chat: peer.chat, width: 860, height: 4900,
                                          type: .init(ui: 14, content: 16), selection: selection)
        defer { fixture.window.close() }
        let ui = ReadingReplayUI(fixture: fixture, output: directory)
        try await fixture.settle()
        do {
            try await fixture.waitForElement { $0.accessibilityIdentifier?() == "edit-more" }
            try await ui.initial(peer: peer)
            try await ui.plotAndTable()
            let cover = try await ui.coverAndReport(peer: peer)
            try await ui.canvas(peer: peer)
            try await ui.results(peer: peer)
            try await ui.source()
            try await ui.revokeImage(cover, peer: peer, workspace: workspace)
        } catch {
            ui.reportMissing()
            throw error
        }
        fixture.window.orderOut(nil)
        try await fixture.settle()
        let reopened = ChatTimelineFixture(workspace: workspace, chat: peer.chat, width: 820, height: 820,
                                           type: .init(ui: 14, content: 16), selection: selection)
        defer { reopened.window.close() }
        try await reopened.waitForElement { $0.accessibilityIdentifier?() == "chat-file-open" }
        try await reopened.settle()
        try await ReadingReplayUI(fixture: reopened, output: directory).checkPreviewLanguage()
        try reopened.capture(to: directory.appending(path: "reopened.png"))
        #expect(peer.reads["canvas-start"] == 1)
        #expect(workspace.state.metrics.requests == peer.initial.state.metrics.requests)
        // A real 401 through the client lease must tear down the entire
        // projected state, not only its image and file controls.
        peer.revoke = true
        let client = try workspace.authenticated()
        do {
            _ = try await client.editResults(peer.reply.id)
            Issue.record("Retired connection unexpectedly returned project edits")
        } catch is CancellationError {}
        try await reopened.settle { !workspace.isConnected && workspace.state.chats.isEmpty }
        #expect(reopened.find(NSTableView.self).isEmpty)
    }
}

@MainActor
private struct ReadingReplayUI {
    let fixture: ChatTimelineFixture
    let output: URL

    private var elements: [AnyObject] {
        _ = fixture.host.accessibilityHitTest(fixture.window.convertPoint(toScreen: .init(x: 20, y: 20)))
        var pending: [AnyObject] = [fixture.host], result = [AnyObject]()
        var seen = Set<ObjectIdentifier>()
        while let element = pending.popLast(), seen.count < 2000 {
            guard seen.insert(ObjectIdentifier(element)).inserted else { continue }
            result.append(element)
            pending += (element.accessibilityChildren?() ?? []).map { $0 as AnyObject }
        }
        return result
    }

    private func title(_ item: AnyObject) -> String {
        if let label = item.accessibilityLabel?(), !label.isEmpty { return label }
        if let title = item.accessibilityTitle?(), !title.isEmpty { return title }
        let value = NSSelectorFromString("accessibilityValue")
        guard let object = item as? NSObject, object.responds(to: value) else { return "" }
        return object.perform(value)?.takeUnretainedValue() as? String ?? ""
    }

    private func matches(_ id: String) -> [AnyObject] {
        elements.filter { $0.accessibilityIdentifier?() == id }
    }

    private func ready(_ id: String, location: Testing.SourceLocation = #_sourceLocation) async throws {
        try await fixture.settle(sourceLocation: location) { !matches(id).isEmpty }
    }

    private func press(_ id: String, location: Testing.SourceLocation = #_sourceLocation) async throws {
        try await fixture.press(id, sourceLocation: location)
        try await fixture.settle(sourceLocation: location)
    }

    func reportMissing() {
        // Never log AX values or unfiltered identifiers, which include file IDs.
        let known = ["chat-reading-widget", "chat-gallery-cover", "chat-chart-data", "command-disclosure",
                     "junit-disclosure", "task-plan-disclosure", "reply-document-workers", "edit-more",
                     "chat-source-list", "chat-math-copy", "chat-code-copy", "chat-file-open", "canvas-start"]
        let ids = Set(elements.compactMap { $0.accessibilityIdentifier?() })
        print("Reading replay controls absent at failure:", known.filter { !ids.contains($0) })
    }

    private var chinese: Bool { output.lastPathComponent == "zh" }

    func checkPreviewLanguage() async throws {
        let label = chinese ? "预览原版" : "Preview original"
        try await fixture.settle { matches("chat-file-open").contains { title($0).contains(label) } }
    }

    func initial(peer: ReadingReplayPeer) async throws {
        try await fixture.waitForElement { item in
            let label = title(item)
            return (label.contains("在读书目") || label.contains("Now reading")) &&
                item.accessibilityPerformPress?() == true
        }
        try await fixture.settle { peer.reads["card", default: 0] >= 2 }
        #expect(peer.card.rows.first?["items.title"] == .string("灯塔以南"))
        #expect(peer.card.rows.first?["items.progress"] == .number(43))
        try await fixture.settle {
            let labels = elements.map(title)
            return labels.contains { $0.contains("灯塔以南") } && labels.contains { $0.contains("43%") }
        }
        try await ready("chat-code-copy")
        try await ready("chat-math-copy")
        try await ready("canvas-start")
        try await ready("chat-chart-data")
        try await ready("chat-gallery-cover")
        try await ready("chat-file-open")
        try await ready("command-disclosure")
        try await ready("junit-disclosure")
        try await ready("task-plan-disclosure")
        try await ready("reply-document-workers")
        try await ready("chat-source-list")
        let labels = elements.map(title)
        #expect(labels.contains { $0.contains(chinese ? "流程图\n" : "Flowchart\n") })
        #expect(!labels.contains { ["Mermaid source", "Show source", "Mermaid 源码", "查看源码"].contains($0) })
        #expect(fixture.find(SelectionTextView.self).contains { $0.string.contains("280") })
        #expect(peer.reads["commands-display"] == nil && peer.reads["commands-testCases"] == nil)
        #expect(peer.pages.isEmpty)
        for kind in ["markdown", "chart", "canvas", "jpeg", "csv", "citations", "summary", "edits", "commands-summary"] {
            #expect(peer.reads[kind, default: 0] > 0, "Missing replay read for \(kind)")
        }
        try fixture.capture(to: output.appending(path: "mixed.png"))
    }

    func plotAndTable() async throws {
        try await fixture.settle { fixture.find(NSTableView.self).contains { $0.numberOfRows == 7 } }
        let control = try #require(fixture.find(NSSegmentedControl.self).first { $0.segmentCount == 3 })
        control.selectedSegment = 2
        try #require(control.sendAction(control.action, to: control.target))
        try await fixture.settle { fixture.find(NSTableView.self).contains { $0.numberOfRows == 2 } }
        try await fixture.settle {
            elements.contains {
                let value = title($0)
                return value.contains(chinese ? "小计 110 分钟" : "Subtotal 110 min")
            }
        }
        let table = try #require(fixture.find(NSTableView.self).first { $0.numberOfRows == 2 })
        table.selectRowIndexes([1], byExtendingSelection: false)
        try await fixture.settle { table.selectedRow == 1 }
        try await press("chat-chart-data")
        try await fixture.settle { fixture.find(NSTableView.self).contains { $0.numberOfRows == 7 } }
        try await press("chat-chart-data")
        try await fixture.settle { table.numberOfRows == 2 && table.selectedRow == 1 }
    }

    func coverAndReport(peer: ReadingReplayPeer) async throws -> UUID {
        let next = try #require(matches("chat-gallery-next").min {
            ($0.accessibilityFrame?().midY ?? 0) < ($1.accessibilityFrame?().midY ?? 0)
        })
        try #require(next.accessibilityPerformPress?() == true)
        try await fixture.settle()
        let images = try #require(peer.reply.presentation?.blocks.filter { $0.kind == "gallery" })
        let cover = try #require(images.dropFirst().first?.artifact?.id)
        let before = peer.artifactReads[cover, default: 0]
        try await press("chat-gallery-cover")
        try await ready("chat-weekly-preview-cover")
        #expect(peer.artifactReads[cover, default: 0] > before)
        try await press("chat-file-open")
        try await ready("chat-weekly-report")
        try await press("chat-file-open")
        try await fixture.settle { matches("chat-weekly-report").isEmpty }
        #expect(!matches("chat-weekly-preview-cover").isEmpty)
        return cover
    }

    func canvas(peer: ReadingReplayPeer) async throws {
        #expect(peer.reads["canvas-start"] == nil)
        try await press("canvas-start")
        try await ready("canvas-pause")
        try await ready("weekly-forecast-weekday")
        let weekday = try #require(matches("weekly-forecast-weekday").first)
        try #require(weekday.accessibilityPerformIncrement?() == true)
        try await fixture.settle { peer.reads["canvas-event"] == 1 }
        try await fixture.settle {
            matches("chat-weekly-preview-forecast").contains { title($0).contains("305") }
        }
        try await press("canvas-pause")
        try await press("canvas-resume")
        try fixture.capture(to: output.appending(path: "forecast.png"))
        try await press("canvas-stop")
        try await fixture.settle { peer.reads["canvas-stop"] == 1 && matches("chat-weekly-preview-forecast").isEmpty }
        try await ready("chat-weekly-preview-cover")
    }

    func results(peer: ReadingReplayPeer) async throws {
        try await press("task-plan-disclosure")
        try await press("task-plan-disclosure")
        try await press("reply-document-workers")
        try await press("command-disclosure")
        try await fixture.settle { peer.reads["commands-display"] != nil }
        try await press("junit-disclosure")
        try await fixture.settle { peer.reads["commands-testCases"] != nil }
        try await fixture.settle {
            let rows = matches("junit-disclosure").map(title)
            return ["total", "average", "weekend"].allSatisfy { name in rows.contains { $0.contains(name) } }
        }
        try fixture.capture(to: output.appending(path: "results.png"))
        let ids = peer.edits.files.map { "edit-file-" + $0.id.uuidString }
        func shown() -> Set<String> { Set(elements.compactMap { $0.accessibilityIdentifier?() }).intersection(ids) }
        #expect(shown() == Set(ids.prefix(3)))
        try await press("edit-more")
        try await fixture.settle { shown() == Set(ids) }
        try await press(ids[0])
        try await fixture.settle { peer.pages.count == 1 }
        try await press("edit-view-all")
        try await fixture.settle { peer.pages.count == 7 }
        try await press("edit-view-all")
    }

    func source() async throws {
        try await press("chat-source-list")
        try await fixture.settle {
            matches("chat-source-list").filter { $0.accessibilityRole?() == .button }.count >= 2
        }
        let marker = try #require(fixture.find(NSButton.self).first {
            $0.accessibilityIdentifier() == "chat-source-marker" && !$0.isHidden
        })
        let prior = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        marker.performClick(nil)
        @MainActor func sourceSheet() -> NSWindow? {
            fixture.window.attachedSheet ?? NSApplication.shared.windows.first {
                !prior.contains(ObjectIdentifier($0)) && $0.isVisible && $0.contentView != nil
            }
        }
        try await fixture.settle { sourceSheet() != nil }
        let sheet = try #require(sourceSheet())
        sheet.ignoresMouseEvents = true
        sheet.alphaValue = 0
        try await fixture.settle {
            guard let view = sheet.contentView else { return false }
            @MainActor func excerpt(_ view: NSView) -> Bool {
                if let field = view as? SelectionTextView {
                    return field.string.contains("海雾散了") || field.string.contains("2026-12-21")
                }
                return view.subviews.contains { excerpt($0) }
            }
            return excerpt(view)
        }
        sheet.cancelOperation(nil)
        try await fixture.settle { !sheet.isVisible && fixture.window.attachedSheet == nil }
    }

    func revokeImage(_ cover: UUID, peer: ReadingReplayPeer, workspace: Workspace) async throws {
        peer.denyImage = cover
        // Simulate a permission-change notification without altering the
        // original message or the bytes of the already issued report.
        workspace.state.revision += 1
        try await fixture.settle { peer.denied.contains(cover) }
        try await fixture.settle { matches("chat-weekly-preview-cover").isEmpty }
        try await ready("chat-chart-data")
        try await ready("chat-file-open")
        try await fixture.settle { fixture.find(NSTableView.self).contains { $0.numberOfRows == 7 } }
        #expect(workspace.state.chats.first?.messages.last == peer.reply)
        try fixture.capture(to: output.appending(path: "cover-revoked.png"))
    }
}
#endif
