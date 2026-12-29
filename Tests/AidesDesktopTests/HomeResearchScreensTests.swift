#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// In a dedicated test process, set AIDES_HOME_RESEARCH_EVIDENCE to a new
/// output directory and filter to this suite. Only our hidden views are drawn.
@MainActor
struct HomeResearchScreensTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_HOME_RESEARCH_EVIDENCE"] != nil))
    func isolatedResearchWindows() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_HOME_RESEARCH_EVIDENCE"])
        try #require(path.hasPrefix("/") && !CloudPreviewData.isPreview)
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }

        // Lazy SwiftUI children can evaluate outside the localization task.
        // The language override is volatile and belongs only to this process.
        let arguments = UserDefaults.standard
        let prior = arguments.volatileDomain(forName: UserDefaults.argumentDomain)
        defer { arguments.setVolatileDomain(prior, forName: UserDefaults.argumentDomain) }
        for english in [false, true] {
            let language: AppLanguage = english ? .english : .simplifiedChinese
            var domain = prior
            domain["aides.language"] = language.rawValue
            arguments.setVolatileDomain(domain, forName: UserDefaults.argumentDomain)
            for compact in [true, false] {
                let suite = "home-research-\(UUID().uuidString)"
                let defaults = try #require(UserDefaults(suiteName: suite))
                defer { defaults.removePersistentDomain(forName: suite) }
                defaults.set(english == compact ? "dark" : "light", forKey: "aides.appearance")
                defaults.set((compact ? DesktopTheme.study : .sunlitIsle).rawValue, forKey: DesktopTheme.preferenceKey)
                defaults.set(compact ? 20 : 13, forKey: DesktopTypography.uiKey)
                defaults.set(compact ? 28 : 16, forKey: DesktopTypography.contentKey)
                let localization = DesktopLocalization(preferences: defaults)
                localization.language = language
                try await DesktopLocalization.$shared.withValue(localization) {
                    try await exercise(english: english, compact: compact, defaults: defaults, in: directory)
                    if compact {
                        try await exercise(english: english, compact: true, defaults: defaults,
                                           in: directory, cancelAfterConfirmation: true)
                    }
                }
            }
        }
    }

    private func exercise(english: Bool, compact: Bool, defaults: UserDefaults, in directory: URL,
                          cancelAfterConfirmation: Bool = false) async throws {
        let workspace = Workspace(preview: true)
        let id = UUID(), device = PairedDevice(name: "Studio")
        // Only install a routing identity. Disable transport before mounting
        // any views so even incidental server requests cannot run.
        let requests = ConnectionRequests(revoked: {})
        requests.invalidate()
        let peer = ServerClient(endpoint: try ServerEndpoint("http://127.0.0.1:53127"),
                                credential: .init(token: "synthetic", deviceID: device.id), requests: requests)
        workspace.previewPeer(peer, cursor: .init(workspaceID: id, generation: UUID(), position: 0))
        try #require(workspace.isPreview && workspace.currentWorkspaceID == id)
        var state = AppState()
        state.devices = [device]
        state.revision = 1
        let connection = CloudPreviewData.save(.chatGPTSubscription, to: &state)
        try #require(state.enableCloudConnection(connection) == true)
        let model = try #require(state.chatModels.first)
        let route = try #require(ChatModelRoute(model, in: state))
        try #require(route.credentialRevision == 1)
        let local = ModelProfile(name: "Workspace MLX", kind: .mlx, endpoint: "", model: "test", downloadAvailable: true)
        state.models.append(local)
        let title = english ? "Exhibition lighting" : "展览布光"
        var chat = Chat(title: title, role: .task)
        chat.modelID = model.id
        state.chats = [chat]
        if cancelAfterConfirmation {
            let area = Area(name: english ? "Gallery" : "展馆", icon: .hammer, sortOrder: 0)
            state.areas = [area]
            state.chats.append(Chat(title: title, role: .task, areaID: area.id))
            let names = ChatReferenceNames(state)
            try #require(names.title(state.chats[0]) != names.title(state.chats[1]))
            try #require(names.title(state.chats[1]).contains(area.name))
        }
        workspace.state = state
        let question = english
            ? "The show opens June 8. Lamp A arrives June 6 and B on June 9. Which leaves a full day for setup?"
            : "6 月 8 日开幕，甲灯 6 日到，乙灯 9 日到。哪款能留出一整天布展？"
        let answer = english
            ? "Lamp A leaves June 7 for setup. Lamp B is due a day after opening. Confirm the delivery time before ordering."
            : "甲灯能留出 6 月 7 日一整天布展。乙灯预计在开幕后一天到达。建议下单前核实到货时刻。"

        var reviewed: HomeResearchReview?
        var confirmations = 0
        func snapshot() -> HomeAgentSnapshot {
            var home = HomeAgentSnapshot(workspaceID: id, revision: workspace.state.revision)
            home.settings.modelID = local.id
            home.modelAvailable = true
            home.research = []
            if let review = reviewed, let task = workspace.state.tasks.first, let input = task.inputMessageID {
                let ref = HomeResearchReference(workspaceID: id, taskID: task.id, requestID: review.proposal.requestID)
                home.research = [.init(reference: ref, chatID: chat.id, chatTitle: title,
                    inputMessageID: input, route: route, contextRevision: review.contextRevision,
                    status: task.status, dispatched: true, updatedAt: task.updatedAt,
                    questionTitle: question)]
            }
            return home
        }
        let cancellation = CancellationProbe()
        let research = HomeResearchAPI(preview: { proposal in
            try #require(proposal.workspaceID == id && proposal.question == question)
            try #require(proposal.chatID == chat.id && proposal.modelID == model.id)
            let review = HomeResearchReview(proposal: proposal, token: UUID(), chatTitle: title, route: route,
                                            contextRevision: 3, preferenceRevision: state.settings.preferenceRevision)
            reviewed = review
            return review
        }, confirm: { review in
            try #require(review == reviewed && confirmations == 0)
            confirmations += 1
            let input = ChatSubmission.messageID(device: device.id, chat: chat.id, request: review.proposal.requestID)
            var run = RunSummary(title: title, chatID: chat.id, modelID: model.id, inputMessageID: input)
            run.status = .running
            workspace.state.chats[0].messages = [Message(question, role: .user, id: input)]
            workspace.state.tasks = [run]
            workspace.state.revision += 1
            return try #require(snapshot().research?.first)
        }, detail: { reference in
            let summary = try #require(snapshot().research?.first)
            try #require(summary.reference == reference)
            return HomeResearchDetail(summary: summary, question: question,
                                      answer: summary.status == .completed ? answer : nil)
        }, cancel: { reference in
            try #require(cancelAfterConfirmation && !cancellation.recorded)
            try #require(reference == snapshot().research?.first?.reference)
            let inspect = try #require(cancellation.inspect)
            try await inspect()
            workspace.state.tasks[0].status = .cancelled
            workspace.state.tasks[0].updatedAt = .now
            workspace.state.revision += 1
            cancellation.recorded = true
            return try #require(snapshot().research?.first)
        })
        let api = HomeAgentAPI(fetch: { snapshot() }, action: { _ in throw CancellationError() },
                               claim: { _ in throw CancellationError() }, research: research)
        workspace.home.connect(workspaceID: id, deviceID: device.id, revision: state.revision, api: api, notices: .disabled)
        defer { workspace.home.disconnect() }
        await workspace.home.refresh()
        try #require(workspace.home.researchLease != nil)

        let reading = HomeAgentReading()
        let privateDraft = english ? "What changed today?" : "今天有哪些变化？"
        reading.draft = privateDraft
        let prefix = (english ? "en" : "zh") + (compact ? "-compact-" : "-wide-")
        let homeSize = compact ? NSSize(width: 820, height: 522) : NSSize(width: 1230, height: 800)
        func showHome(_ step: String) async throws {
            let scene = WorkspaceView(canvasWorkspace: workspace, updates: DesktopUpdates(), location: .home,
                                      page: .homeAgent, settings: nil, search: false, home: reading)
            let home = mount(scene, size: homeSize, defaults: defaults)
            defer { home.contentView = nil; home.close() }
            try await capture(home, in: directory, name: prefix + step, control: "home-research")
        }
        if !cancelAfterConfirmation { try await showHome("home") }

        // Mount the production sheet separately so AppKit never orders it in.
        let draft = reading.research
        draft.show(in: workspace)
        try #require(draft.presented && draft.question.isEmpty)
        draft.question = question
        draft.chatID = chat.id
        draft.modelID = model.id
        let size = compact ? NSSize(width: 390, height: 455) : NSSize(width: 620, height: 640)
        let destination = DestinationProbe()
        let content = HomeResearchSheet(workspace: workspace, draft: draft)
            .environment(\.chatMessageNavigation, ChatMessageNavigation { destination.opened.append($0) })
        let sheet = mount(content, size: size, defaults: defaults)
        defer { sheet.close() }
        func save(_ step: String, _ control: String) async throws {
            try await capture(sheet, in: directory, name: prefix + step, control: "home-research-" + control)
        }
        if cancelAfterConfirmation {
            // Same title in two scopes. Changing the picker selection cannot
            // prepare, approve or re-route an earlier preview.
            draft.chatID = state.chats[1].id
            try await save("other-chat", "chat")
            try #require(draft.canPrepare(in: workspace) && reviewed == nil)
            draft.chatID = chat.id
            try await save("selected-chat", "chat")
        } else {
            try await save("question", "preview")
        }
        try #require(reviewed == nil && confirmations == 0 && draft.canPrepare(in: workspace))
        try #require(control("home-research-preview", in: sheet, press: true))
        try await waitFor { draft.review != nil }
        let review = try #require(draft.review)
        try await save(cancelAfterConfirmation ? "same-title-preview" : "preview", "confirm")
        try #require(reviewed == review && confirmations == 0 && draft.canConfirm(review, in: workspace))
        try #require(control("home-research-confirm", in: sheet, press: true))
        try await waitFor { draft.selected(in: workspace) != nil && !draft.busy }
        let task = try #require(draft.selected(in: workspace))
        try #require(task.status == .running && confirmations == 1)
        if cancelAfterConfirmation {
            // Enter the same handler as the destructive confirmation button,
            // without ordering an AppKit alert or sending keys to the user.
            cancellation.inspect = {
                try #require(draft.cancelling && draft.selected(in: workspace)?.status == .running)
                try await save("cancelling", "progress")
            }
            defer { cancellation.inspect = nil }
            await draft.cancel(task.reference, in: workspace)
            try #require(cancellation.recorded && !draft.cancelling && confirmations == 1)
            try #require(draft.selected(in: workspace)?.status == .cancelled)
            try await save("cancelled", "open")
            #expect(!control("home-research-cancel", in: sheet))
            #expect(workspace.state.chats[1].messages.isEmpty && task.chatID == chat.id)
            #expect(reading.draft == privateDraft && draft.report(in: workspace)?.answer == nil)
            return
        }
        try await save("running", "cancel")
        try #require(draft.report(in: workspace)?.question == question)
        try #require(control("home-research-close", in: sheet, press: true))
        try await waitFor { !draft.presented }
        try await showHome("home-running")

        workspace.state.tasks[0].status = .completed
        workspace.state.tasks[0].updatedAt = .now
        workspace.state.chats[0].messages.append(Message(answer, role: .assistant, id: task.id))
        workspace.state.revision += 1
        await workspace.home.refresh()
        draft.show(in: workspace)
        try #require(draft.page == .list && draft.report(in: workspace) == nil)
        try await save("tasks", "detail-" + task.id.uuidString)
        try #require(control("home-research-detail-" + task.id.uuidString, in: sheet, press: true))
        try await waitFor { draft.report(in: workspace)?.answer == answer }
        try await save("report", "open")
        try #require(draft.report(in: workspace)?.answer == answer)
        let original = try #require(task.original(in: workspace.state))
        try #require(destination.opened.isEmpty)
        try #require(control("home-research-open", in: sheet, press: true))
        try await waitFor { !destination.opened.isEmpty }
        #expect(destination.opened == [original])
        #expect(reading.draft == privateDraft && confirmations == 1 && workspace.state.metrics.requests == 0)
    }

    @MainActor private final class CancellationProbe {
        var inspect: (@MainActor () async throws -> Void)?
        var recorded = false
    }

    @MainActor private final class DestinationProbe {
        var opened = [HandoffNotice.Destination]()
    }

    private func waitFor(_ ready: () -> Bool, at site: Testing.SourceLocation = #_sourceLocation) async throws {
        for _ in 0..<40 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(ready(), sourceLocation: site)
    }

    private func mount<V: View>(_ view: V, size: NSSize, defaults: UserDefaults) -> NSWindow {
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height)
            .desktopWindowStyle().defaultAppStorage(defaults))
        let window = NSWindow(contentRect: .init(origin: .zero, size: size), styleMask: .titled,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        return window
    }

    private func capture(_ window: NSWindow, in directory: URL, name: String, control: String) async throws {
        let host = try #require(window.contentView)
        for _ in 0..<5 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
        }
        func save(_ suffix: String) throws {
            try #require(!window.isVisible)
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let data = try #require(rep.representation(using: .png, properties: [:]))
            try data.write(to: directory.appending(path: name + suffix + ".png"), options: .withoutOverwriting)
        }
        try save("")
        // Show the unmodified first viewport as well as the lower controls,
        // route or report when necessary. Do not scroll the editor itself.
        func body(in node: NSView) -> NSScrollView? {
            if let scroll = node as? NSScrollView, let document = scroll.documentView,
               !(document is NSTextView), scroll.bounds.width > 300,
               document.bounds.height > scroll.contentView.bounds.height + 2 { return scroll }
            for child in node.subviews {
                if let found = body(in: child) { return found }
            }
            return nil
        }
        if control != "home-research", let scroll = body(in: host), let document = scroll.documentView {
            let clip = scroll.contentView
            let previous = clip.bounds.origin
            try #require(clip.bounds.height > 0)
            let end = document.bounds.maxY - clip.bounds.height
            let steps = min(6, max(1, Int(ceil(end / (clip.bounds.height * 0.9)))))
            for index in 1...steps {
                let offset = end * CGFloat(index) / CGFloat(steps)
                clip.scroll(to: .init(x: 0, y: offset))
                scroll.reflectScrolledClipView(clip)
                try await Task.sleep(for: .milliseconds(120))
                host.layoutSubtreeIfNeeded()
                #expect(abs(clip.bounds.minY - offset) < 2)
                try save(index == steps ? "-lower" : "-more-\(index)")
            }
            clip.scroll(to: previous)
            scroll.reflectScrolledClipView(clip)
        }
        for _ in 0..<12 {
            if self.control(control, in: window) { return }
            try await Task.sleep(for: .milliseconds(50))
            host.layoutSubtreeIfNeeded()
        }
        #expect(self.control(control, in: window, diagnose: true), "Missing \(control) in \(name)")
    }

    private func control(_ id: String, in window: NSWindow, press: Bool = false, diagnose: Bool = false) -> Bool {
        guard let host = window.contentView else { return false }
        var windows: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows)
        _ = host.accessibilityHitTest(window.convertPoint(toScreen: .init(x: 20, y: 20)))
        var pending = [host as AnyObject]
        var seen = Set<ObjectIdentifier>()
        while let node = pending.popLast(), seen.count < 1000 {
            guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
            if diagnose {
                print("Synthetic research control", String(describing: type(of: node)),
                      node.accessibilityIdentifier?() ?? "-", node.accessibilityLabel?() ?? "-")
            }
            if node.accessibilityIdentifier?() == id, !press || node.accessibilityPerformPress?() == true { return true }
            pending += (node.accessibilityChildren?() ?? []).map { $0 as AnyObject }
        }
        return false
    }
}
#endif
