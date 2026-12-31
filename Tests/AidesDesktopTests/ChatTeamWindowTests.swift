#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

extension SubagentComparisonDesktopTests {
    /// All press targets and captures belong to this test process. This is
    /// separate from the transport assertions, which run without a display.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEAM_REVIEW_SCREENSHOTS"] != nil))
    func continuingTeamFromThePlusMenu() async throws {
        try #require(ProcessInfo.processInfo.environment["AIDES_CHAT_TIMELINE_LIVE"] != "1")
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_TEAM_REVIEW_SCREENSHOTS"])
        try #require(path.hasPrefix("/") && !FileManager.default.fileExists(atPath: path))
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let defaults = UserDefaults.standard, key = UserDefaults.argumentDomain
        let prior = defaults.volatileDomain(forName: key)
        defer { defaults.setVolatileDomain(prior, forName: key) }
        for language in [AppLanguage.simplifiedChinese, .english] {
            var domain = prior
            domain["aides.language"] = language.rawValue
            defaults.setVolatileDomain(domain, forName: key)
            let suite = "synthetic.chat.team.window." + UUID().uuidString
            let preferences = try #require(UserDefaults(suiteName: suite))
            defer { preferences.removePersistentDomain(forName: suite) }
            let localization = DesktopLocalization(preferences: preferences)
            localization.language = language
            try await DesktopLocalization.$shared.withValue(localization) {
                for materials in [false, true] {
                    try await isolated(window: true) { peer in
                        try await exerciseTeam(peer, chinese: language == .simplifiedChinese,
                                               directory: directory, materials: materials)
                    }
                }
            }
        }
    }

    private func exerciseTeam(_ peer: ComparisonDesktopPeer, chinese: Bool, directory: URL, materials: Bool) async throws {
        let first = TurnOption(UUID(), .reference, chinese ? "北厅报价.pdf" : "North Hall quote.pdf", "", eligible: true, version: 1)
        let second = TurnOption(UUID(), .reference, chinese ? "西厅报价.pdf" : "West Hall quote.pdf", "", eligible: true, version: 2)
        let other = TurnOption(UUID(), .reference, "Unselected.pdf", "", eligible: true)
        var options = ContextOptions(revision: 7, items: materials ? [second, other, first] : [])
        options.subagentVersion = 1
        options.sharedSubagentVersion = 2
        peer.legacyOptions = options
        peer.acceptShared = true
        let workspace = peer.workspace
        let selected = materials ? [first.id, second.id] : []
        if materials {
            // Independently reviewed materials, in the opposite order to
            // the menu. No method of discovery grants access to the third.
            let target = try #require(ChatTurnTarget(workspace, chat: peer.chat, model: peer.model))
            var staged = target.initialSelection(options.revision)
            staged.approved = selected
            staged.documents = selected
            workspace.turnSelections[peer.chat.id] = staged
        }
        let baseline = ChatReviewBaseline(workspace.turnSelections[peer.chat.id])
        let view = ChatTimelineFixture(workspace: workspace, chat: peer.chat, width: 470, height: 750,
                                       dark: !chinese, type: DesktopTypography(ui: 18))
        defer { view.window.close() }
        let events = FollowUpInteractionTests()
        let message = chinese ? "请分别核对两笔报价，然后说明差异。" : "Check the two estimates and explain the differences."
        try await view.settle { view.find(ComposerTextView.self).count == 1 }
        let editor = try await events.type(message, in: view)
        let prefix = (chinese ? "zh" : "en") + (materials ? "-documents" : "")
        func capture(_ host: NSView, _ name: String) throws {
            host.layoutSubtreeIfNeeded()
            let pixels = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: pixels)
            let data = try #require(pixels.representation(using: .png, properties: [:]))
            try data.write(to: directory.appending(path: "\(prefix)-\(name).png"), options: .atomic)
        }
        func control(_ id: String, in host: NSView, press: Bool = false) -> Bool {
            host.layoutSubtreeIfNeeded()
            if let window = host.window {
                _ = host.accessibilityHitTest(window.convertPoint(toScreen: CGPoint(x: 10, y: 10)))
            }
            return events.element(in: host) {
                $0.accessibilityIdentifier?() == id && $0.isAccessibilityEnabled?() == true &&
                    (!press || $0.accessibilityPerformPress?() == true)
            }
        }
        try await view.waitForElement {
            $0.accessibilityIdentifier?() == "chat-send-draft" && $0.isAccessibilityEnabled?() == true
        }
        let initialProbes = peer.probes.count
        #expect(initialProbes == (materials ? 1 : 0) && peer.messagePaths.isEmpty)
        for confirm in [false, true] {
            try await view.press("chat-attachments")
            try await view.settle { view.window.childWindows?.contains { $0.isVisible } == true }
            let popup = try #require(view.window.childWindows?.first { $0.isVisible })
            popup.alphaValue = 0
            let menu = try #require(popup.contentView)
            try await view.settle { control("chat-review-subtasks-once", in: menu) }
            if !confirm && !materials { try capture(menu, "menu") }
            try #require(control("chat-review-subtasks-once", in: menu, press: true))
            try await view.settle { view.window.attachedSheet != nil }
            let panel = try #require(view.window.attachedSheet)
            panel.alphaValue = 0
            let sheet = try #require(panel.contentView)
            try await view.settle { control("shared-checks-confirm", in: sheet) }
            let title = chinese ? "允许本次分工并发送" : "Allow subtasks and send"
            #expect(events.element(in: sheet) {
                $0.accessibilityIdentifier?() == "shared-checks-confirm" &&
                    ($0.accessibilityLabel?() == title || $0.accessibilityTitle?() == title)
            })
            #expect(peer.messagePaths.isEmpty && baseline.matches(workspace.turnSelections[peer.chat.id]))
            #expect(peer.probes.count == initialProbes + (confirm ? 2 : 1))
            if !confirm {
                if materials {
                    panel.setContentSize(CGSize(width: 368, height: 702))
                    try await view.settle()
                }
                try capture(sheet, "review")
                if materials {
                    func scrollView(_ host: NSView) -> NSScrollView? {
                        if let scroll = host as? NSScrollView,
                           (scroll.documentView?.bounds.height ?? 0) > scroll.contentView.bounds.height {
                            return scroll
                        }
                        for subview in host.subviews {
                            if let scroll = scrollView(subview) { return scroll }
                        }
                        return nil
                    }
                    if let scroll = scrollView(sheet), let document = scroll.documentView {
                        let end = max(0, document.bounds.height - scroll.contentView.bounds.height)
                        scroll.contentView.scroll(to: NSPoint(x: 0, y: document.isFlipped ? end : 0))
                        scroll.reflectScrolledClipView(scroll.contentView)
                        try await view.settle()
                    }
                    _ = sheet.accessibilityHitTest(panel.convertPoint(toScreen: CGPoint(x: 10, y: 10)))
                    var labels = [String: [String]]()
                    _ = events.element(in: sheet) { node in
                        if let id = node.accessibilityIdentifier?(), id.hasPrefix("shared-checks-source-") {
                            labels[id] = [node.accessibilityLabel?(), node.accessibilityTitle?(),
                                          (node.accessibilityValue?() as Any?) as? String].compactMap { $0 }
                        }
                        return false
                    }
                    #expect(labels.count == 2)
                    for (index, item) in [first, second].enumerated() {
                        let label = (chinese ? "文档 " : "Document ") + String(index + 1) + " " + item.label
                        let values = labels["shared-checks-source-\(index)"] ?? []
                        #expect(values.contains(label))
                    }
                    try capture(sheet, "sources")
                }
            }
            try #require(control(confirm ? "shared-checks-confirm" : "shared-checks-cancel", in: sheet, press: true))
            try await view.settle { view.window.attachedSheet == nil }
            if !confirm {
                #expect(editor.string == message && peer.messagePaths.isEmpty)
                #expect(baseline.matches(workspace.turnSelections[peer.chat.id]))
            }
        }
        try await view.settle { !workspace.isWorking && (!peer.submissions.isEmpty || workspace.error != nil) }
        try #require(peer.submissions.count == 1)
        let submitted = try #require(peer.submissions.first)
        let receipt = ChatSubmission.messageID(device: peer.device, chat: peer.chat.id, request: submitted.requestID)
        let stored = try #require(workspace.state.chats.first(where: { $0.id == peer.chat.id })?.messages.last)
        #expect(stored.id == receipt && stored.role == .user && stored.text == message)
        #expect(submitted.text == message && submitted.selection.sharedSubagentInput?.continuing == true)
        #expect(submitted.selection.approved == selected && submitted.selection.documents == selected)
        #expect(peer.bodies.allSatisfy { !$0.contains(other.id.uuidString) })
        #expect(workspace.turnSelections[peer.chat.id] == nil && peer.messagePaths.count == 1)
        // The first delivery moves the composer from the empty chat into
        // the timeline. Inspect the visible editor, not the detached view.
        try await view.settle {
            let live = view.find(ComposerTextView.self)
            return live.count == 1 && live.first?.string.isEmpty == true
        }
        let scheme: ColorScheme = chinese ? .light : .dark
        if materials {
            try await runningTeam(view, scheme: scheme, capture: capture)
            return
        }
        let progress = ChatContinuingProgressTests.progressSample()
            .frame(width: 290, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(14)
            .background(DesktopSurface.chat(in: scheme))
            .desktopColors()
            .environment(\.desktopTypography, DesktopTypography(ui: 19))
            .environment(\.colorScheme, scheme)
        let sample = NSHostingView(rootView: progress)
        sample.frame = CGRect(origin: .zero, size: sample.fittingSize)
        view.host.addSubview(sample)
        defer { sample.removeFromSuperview() }
        try await view.settle()
        try capture(sample, "progress")
    }

    private func runningTeam(_ view: ChatTimelineFixture, scheme: ColorScheme,
                             capture: (NSView, String) throws -> Void) async throws {
        var first = SubagentProgress(id: UUID(), ordinal: 1, local: false, source: .document,
                                     sourceOrdinal: 2, continuing: true)
        var second = SubagentProgress(id: UUID(), ordinal: 2, local: false, source: .document,
                                      sourceOrdinal: 1, continuing: true)
        first.start(at: Date.now.addingTimeInterval(-12))
        first.account(modelCalls: 1, inputTokens: 640, outputTokens: nil)
        second.start(at: Date.now.addingTimeInterval(-14))
        second.finish(.completed, at: Date.now.addingTimeInterval(-4))
        second.followUp()
        second.start(at: Date.now.addingTimeInterval(-3))
        second.account(modelCalls: 2, inputTokens: 1802, outputTokens: nil)
        let agents = [first, second]
        try #require(SubagentProgress.valid(agents, status: .running))
        var stopped = [UUID]()
        let progress = VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: ChatSubagentProgress.summary(agents))
            ChatSubagentProgress(agents: agents, stopping: [first.id]) { stopped.append($0.id) }
        }
        .frame(width: 290, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .padding(14)
        .background(DesktopSurface.chat(in: scheme))
        .desktopColors()
        .environment(\.desktopTypography, DesktopTypography(ui: 19))
        .environment(\.colorScheme, scheme)
        let sample = NSHostingView(rootView: progress)
        sample.frame = CGRect(origin: .zero, size: sample.fittingSize)
        view.host.addSubview(sample)
        defer { sample.removeFromSuperview() }
        let events = FollowUpInteractionTests()
        try await view.settle {
            _ = sample.accessibilityHitTest(view.window.convertPoint(toScreen: CGPoint(x: 10, y: 10)))
            return events.element(in: sample) {
                $0.accessibilityIdentifier?() == "stop-subagent-1" && $0.isAccessibilityEnabled?() == false
            }
        }
        try capture(sample, "running")
        try #require(events.element(in: sample) {
            $0.accessibilityIdentifier?() == "stop-subagent-2" && $0.isAccessibilityEnabled?() == true &&
                $0.accessibilityPerformPress?() == true
        })
        #expect(stopped == [second.id])
    }
}
#endif
