import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct SharedTaskApprovalTests {
    private let operation = UUID(), origin = UUID(), host = UUID(), approver = UUID()
    private func question(_ id: UUID) -> ServiceApprovalPrompt {
        .init(id: id, operationID: operation, provider: "Synthetic", account: "Demo", tool: "search",
              message: "Only the selected records.", question: "Continue?", choices: [
                .init(id: "allow", label: "Allow", persistent: false, denies: false),
                .init(id: "deny", label: "Deny", persistent: false, denies: true)
              ], expiresAt: .now.addingTimeInterval(90))
    }

    private func metadata(_ id: UUID) -> ServiceApprovalState {
        var state = ServiceApprovalState(prompt: nil)
        state.operationID = operation
        state.promptID = id
        state.originDevice = origin
        state.executionDevice = host
        state.approver = approver
        return state
    }

    @Test func summaryDoesNotFetchBodyAndOnlyCurrentQuestionCanBeAnswered() async throws {
        let monitor = ServiceApprovalMonitor()
        var pending = UUID()
        var reads: [UUID] = []
        var posts: [ServiceApprovalAnswer] = []
        var connected = true
        func update() async {
            _ = await monitor.refresh(current: { connected }, lookup: { metadata(pending) }) { id, answer in
                if let answer { posts.append(answer); return .init(prompt: nil) }
                reads.append(id)
                return .init(prompt: question(id))
            }
        }
        await update()
        await update()
        #expect(reads.isEmpty && posts.isEmpty)
        #expect(monitor.question?.devices == DecisionDevices(origin: origin, executor: host, approver: approver))
        let first = try #require(monitor.review)
        #expect(await first.refresh())
        let initial = pending
        #expect(reads == [initial] && first.prompt?.id == initial)
        pending = UUID()
        await update()
        #expect(first.prompt == nil)
        await first.respond(to: initial, choice: "allow")
        #expect(reads == [initial] && posts.isEmpty)
        let next = try #require(monitor.review)
        #expect(await next.refresh())
        await next.respond(to: pending, choice: "deny")
        await next.respond(to: pending, choice: "allow")
        #expect(posts.count == 1 && posts.first?.choice == "deny")
        #expect(!next.canOpen(pending))
        pending = UUID()
        await update()
        let third = try #require(monitor.review)
        #expect(await third.refresh())
        connected = false
        await third.respond(to: pending, choice: "allow")
        await update()
        #expect(posts.count == 1 && monitor.review == nil && third.prompt == nil)
    }

    @Test func stalePayloadAndReplacementSessionAreRejected() async throws {
        let monitor = ServiceApprovalMonitor()
        let pending = UUID()
        _ = await monitor.refresh(current: { true }, lookup: { metadata(pending) }) { _, answer in
            #expect(answer == nil)
            return .init(prompt: question(UUID()))
        }
        let original = try #require(monitor.review)
        #expect(await original.refresh())
        #expect(original.prompt == nil)
        _ = await monitor.refresh(current: { true }, lookup: {
            monitor.reset()
            return metadata(pending)
        }) { _, _ in
            Issue.record("Stale summary should not be inspected")
            return .init(prompt: nil)
        }
        #expect(monitor.review == nil && monitor.question == nil)
        let legacy = question(UUID())
        #expect(ServiceQuestion(.init(prompt: legacy))?.id == legacy.id)
        #expect(ServiceQuestion(.init(prompt: nil)) == nil)
    }

    @Test func policyConfirmationIsBoundToTheOriginalChatAndSession() throws {
        let workspace = Workspace(preview: true)
        let chat = Chat(title: "Example", role: .task)
        let draft = try #require(ApprovalModeTarget(chat, workspace: workspace))
        #expect(draft.available(in: workspace))
        workspace.state.chats = [chat]
        #expect(!draft.available(in: workspace))
        let live = try #require(ApprovalModeTarget(chat, workspace: workspace))
        #expect(live.available(in: workspace))
        workspace.state.chats[0].approval = ApprovalSetting(.delegate)
        #expect(!live.available(in: workspace))
        workspace.state.chats = [chat]
        workspace.deviceID = UUID()
        #expect(!live.available(in: workspace))
    }

    @Test func operationRolesAndResultsAreServerOwned() {
        var details = OperationDetails(entries: [])
        #expect(details.devices == DecisionDevices(origin: nil, executor: nil) && details.displayStatus == nil)
        details.originDevice = origin
        details.executionDevice = host
        details.approver = approver
        details.serviceApprover = UUID()
        #expect(details.devices == DecisionDevices(origin: origin, executor: host, approver: approver,
                                                    serviceApprover: details.serviceApprover))
        for status in ["waiting", "approved", "denied", "dispatching", "unknown", "ok", "failed", "cancelled"] {
            details.decisionStatus = status
            #expect(details.displayStatus != nil)
            #expect(details.decision(approve: true, at: .now) == nil)
        }
        details.decisionStatus = "untrusted"
        #expect(details.displayStatus == nil)
    }

    #if DEBUG
    @Test func cloudAndLocalSendLabelsAreDistinctAndLocalized() throws {
        let suite = "test.decision.lang." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let language = DesktopLocalization(preferences: preferences)
        let cloud = ModelProfile(name: "Fixture", kind: .chatGPT, endpoint: "", model: "model")
        let local = ModelProfile(name: "LocalDemo", kind: .mlx, endpoint: "", model: "model")
        DesktopLocalization.$shared.withValue(language) {
            language.language = .english
            #expect(ChatView.sendLabel(for: cloud).contains("Fixture in the cloud once"))
            #expect(ChatView.sendLabel(for: local) == "Send to local model LocalDemo")
            language.language = .simplifiedChinese
            #expect(ChatView.sendLabel(for: cloud).contains("仅本次"))
            #expect(ChatView.sendLabel(for: local) == "发送到本地模型 LocalDemo")
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_DECISION_PREVIEWS"] != nil))
    func syntheticReviewSheets() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_DECISION_PREVIEWS"])
        let folder = URL(fileURLWithPath: path)
        let suite = "test.decision.view." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let language = DesktopLocalization(preferences: preferences)
        try await DesktopLocalization.$shared.withValue(language) {
            for dark in [false, true] {
                language.language = dark ? .simplifiedChinese : .english
                let fixture = ProjectActivityInboxTests.Fixture()
                fixture.translation = true
                let inbox = await fixture.open()
                let item = try #require(inbox.items.first)
                await inbox.inspect(item)
                let review = try #require(inbox.reviewing)
                let workspace = Workspace(preview: true)
                let reviewer = PairedDevice(name: "Laptop B")
                workspace.previewConnection(.init(mode: .remote("https://fixture.example.invalid")))
                workspace.state.devices = [fixture.laptop, fixture.desktop, reviewer]
                workspace.state.projects = [Project(name: "Planning", areaID: fixture.area, id: fixture.project)]
                workspace.deviceID = reviewer.id
                workspace.files.board.host = fixture.desktop.id
                let lines = review.item.devices.labels(in: workspace, reviewing: true)
                #expect(lines.count == 4 && lines.contains(workspace.workspaceHostLabel))
                #expect(!lines.joined().contains(" · ") && !review.item.source.contains(" · "))
                let service = ServiceApprovalSheet(prompt: question(UUID()), devices: lines) { _ in Issue.record("Unexpected submission") }
                let component = ComponentApprovalSheet(source: item.source, summary: review.summary, detail: review.detail,
                    devices: lines, expires: item.expires, operationTitle: inbox.operationTitle(item),
                    project: inbox.projectName(in: workspace)) { _ in Issue.record("Unexpected submission") }
                for (name, content) in [("service", AnyView(service)), ("component", AnyView(component))] {
                    let root = content.background(Color(nsColor: .windowBackgroundColor))
                        .environment(\.desktopTypography, DesktopTypography(ui: dark ? 20 : 13))
                        .environment(\.desktopAccent, DesktopAccent(dark ? .orange : .blue))
                        .environment(\.colorScheme, dark ? .dark : .light)
                    let view = NSHostingView(rootView: root)
                    let window = NSWindow(contentRect: NSRect(origin: .zero, size: view.fittingSize),
                        styleMask: [.titled, .closable], backing: .buffered, defer: false)
                    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    window.isReleasedWhenClosed = false
                    defer { window.close() }
                    window.contentView = view
                    window.alphaValue = 0
                    window.orderBack(nil)
                    try await Task.sleep(for: .milliseconds(100))
                    view.layoutSubtreeIfNeeded()
                    @MainActor func capture(_ suffix: String) throws {
                        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                        view.cacheDisplay(in: view.bounds, to: image)
                        let bytes = try #require(image.representation(using: .png, properties: [:]))
                        try bytes.write(to: folder.appending(path: name + suffix + ".png"))
                    }
                    try capture(dark ? "-zh-dark" : "-en-light")
                    if dark {
                        @MainActor func scrollView(in parent: NSView) -> NSScrollView? {
                            if let scroll = parent as? NSScrollView { return scroll }
                            for child in parent.subviews {
                                if let scroll = scrollView(in: child) { return scroll }
                            }
                            return nil
                        }
                        let scroll = try #require(scrollView(in: view))
                        let document = try #require(scroll.documentView)
                        let clip = scroll.contentView
                        let offset = document.bounds.height - clip.bounds.height
                        #expect(offset > 0)
                        clip.scroll(to: NSPoint(x: 0, y: document.isFlipped ? offset : 0))
                        scroll.reflectScrolledClipView(clip)
                        try await Task.sleep(for: .milliseconds(100))
                        try capture("-zh-dark-end")
                    }
                }
            }
        }
    }
    #endif
}
#if DEBUG
extension SharedTaskApprovalTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_DECISION_PREVIEWS"] != nil))
    func pairedQuestionLoadsOnlyAfterClickAndWithdrawsWhenAnsweredElsewhere() async throws {
        let monitor = ServiceApprovalMonitor()
        let id = UUID()
        var reads = 0
        var posts = 0
        _ = await monitor.refresh(current: { true }, lookup: { metadata(id) }) { requested, answer in
            if answer != nil { posts += 1; return .init(prompt: nil) }
            reads += 1
            #expect(requested == id)
            return .init(prompt: question(requested))
        }
        let review = try #require(monitor.review)
        let root = ServiceApprovalView(review: review, pending: id, devices: ["Studio", "Laptop"])
            .frame(width: 320, height: 60)
        let view = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: view.fittingSize),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = view
        window.alphaValue = 0
        window.orderBack(nil)
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        #expect(reads == 0 && posts == 0)
        for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(with: kind, location: NSPoint(x: 60, y: 30),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            window.sendEvent(event)
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while window.attachedSheet?.isVisible != true && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        try #require(window.attachedSheet?.isVisible == true)
        #expect(reads == 1 && posts == 0)
        _ = await monitor.refresh(current: { true }, lookup: { .init(prompt: nil) }) { _, _ in
            Issue.record("Withdrawn requests cannot be submitted")
            return .init(prompt: nil)
        }
        while window.attachedSheet != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        #expect(window.attachedSheet == nil && review.prompt == nil && posts == 0)
    }
}
#endif
