import AidesCore
import AppKit
import Foundation
import SwiftUI
import Testing
@testable import AidesDesktop

/// Keep ImageRenderer samples in the palette's sRGB space. NSBitmapImageRep
/// colorAt can reinterpret a CGImage in the device profile before conversion.
@MainActor
func desktopSample(_ image: CGImage, x: Int, y: Int) throws -> NSColor {
    let patch = try #require(image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
    let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let context = try #require(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
        bytesPerRow: 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setBlendMode(.copy)
    context.draw(patch, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    let pixel = try #require(context.data?.assumingMemoryBound(to: UInt8.self))
    return NSColor(srgbRed: CGFloat(pixel[0]) / 255, green: CGFloat(pixel[1]) / 255,
                   blue: CGFloat(pixel[2]) / 255, alpha: CGFloat(pixel[3]) / 255)
}

@MainActor
struct ApprovalMenuTests {
    @Test func explicitApprovalIsScopedToOneDraftAndDoesNotStartAnOperation() async throws {
        let workspace = Workspace(preview: true)
        let first = Chat(title: "Synthetic", role: .task)
        let other = Chat(title: "Elsewhere", role: .task)
        #expect(workspace.approvalMode(for: first) == .ask)
        await workspace.chooseApproval(.full, for: first)
        #expect(workspace.approvalMode(for: first) == .ask)
        await workspace.chooseApproval(.full, for: first, confirmed: true)
        #expect(workspace.approvalMode(for: first) == .full)
        #expect(workspace.approvalMode(for: other) == .ask)
        #expect(workspace.projectSelections.isEmpty)
        await workspace.chooseApproval(.delegate, for: first)
        #expect(workspace.approvalMode(for: first) == .delegate)
        await workspace.chooseApproval(.ask, for: first)
        #expect(workspace.draftApprovals == [first.id: .ask])
    }

    @Test func projectDefaultAndExplicitReviewStayDistinctAcrossDraftsAndLiveState() async throws {
        let workspace = Workspace(preview: true)
        let chat = Chat(title: "Review", role: .task, projectID: UUID(), areaID: UUID())
        let draft = try #require(ApprovalModeTarget(chat, workspace: workspace))
        #expect(draft.choice == .project && draft.choice.checkMode == .ask)
        #expect(ChatApprovalChoice.options(for: chat) == [.project, .mode(.ask), .mode(.delegate), .mode(.full)])
        let ask = ChatApprovalChoice.mode(.ask)
        for language in [AppLanguage.english, .simplifiedChinese] {
            #expect(L10n.lookup(draft.choice.label.key, language: language) != L10n.lookup(ask.label.key, language: language))
            let description = L10n.lookup(ask.explanation(for: chat).key, language: language)
            #expect(description.contains(language == .english ? "direct editing" : "直接编辑"))
            let project = L10n.lookup(draft.choice.explanation(for: chat).key, language: language)
            #expect(project.contains(L10n.lookup("Suggest file changes", language: language)))
            #expect(project.contains(language == .english ? "eligible saves" : "符合条件的保存操作"))
            let delegated = L10n.lookup(ChatApprovalChoice.mode(.delegate).explanation(for: chat).key, language: language)
            #expect(delegated.contains(language == .english ? "You confirm manual proposals" : "手动提案仍由你确认"))
        }
        await workspace.chooseApprovalChoice(ask, for: chat)
        #expect(!draft.available(in: workspace))
        #expect(workspace.draftApprovals[chat.id] == .ask && workspace.approvalChoice(for: chat) == ask)
        await workspace.chooseApprovalChoice(.project, for: chat)
        #expect(workspace.approvalChoice(for: chat) == ask)
        await workspace.chooseApprovalChoice(.project, for: chat, confirmed: true)
        #expect(workspace.draftApprovals[chat.id] == nil && workspace.approvalChoice(for: chat) == .project)

        workspace.state.chats = [chat]
        let saved = try #require(ApprovalModeTarget(chat, workspace: workspace))
        #expect(saved.choice == .project)
        let legacy = Data(#"{"mode":"ask","version":"8193907F-F787-48CA-ACA2-64DBB725511B"}"#.utf8)
        workspace.state.chats[0].approval = try JSONDecoder().decode(ApprovalSetting.self, from: legacy)
        #expect(!saved.available(in: workspace))
        #expect(workspace.approvalChoice(for: chat) == ask)
        workspace.state.chats[0].approval = ApprovalSetting(.ask, followsProjectAccess: true)
        #expect(workspace.approvalChoice(for: chat) == .project)
        #expect(workspace.approvalMode(for: chat) == .ask)
    }

    @Test func openFormIsInvalidatedByAnotherClientsPolicyOrBindingChange() async throws {
        let workspace = Workspace(preview: true)
        let model = try #require(workspace.state.chatModels.first(where: { $0.kind == .mlx }))
        let binding = CheckBinding(id: UUID(), platform: .trustedMac, canReport: true)
        let area = UUID()
        var project = Project(name: "Fixture", areaID: area)
        project.checkBinding = binding
        workspace.state.projects.append(project)
        let chat = Chat(title: "Review", role: .task, projectID: project.id, areaID: area)
        let selection = ProjectSelection(modelID: model.id, projectID: project.id, areaID: area, binding: binding,
                                         mode: .ask, policy: nil, runCheck: true, report: nil)
        #expect(workspace.canUse(selection, for: chat, model: model))
        await workspace.chooseApproval(.delegate, for: chat)
        #expect(!workspace.canUse(selection, for: chat, model: model))
        await workspace.chooseApproval(.ask, for: chat)
        var remote = chat
        remote.approval = ApprovalSetting(.ask)
        workspace.state.chats = [remote]
        #expect(!workspace.canUse(selection, for: chat, model: model))
        workspace.state.chats = [chat]
        workspace.state.projects[0].checkBinding = nil
        #expect(!workspace.canUse(selection, for: chat, model: model))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_APPROVAL_RENDER"] != nil))
    func approvalTriggerFitsItsFullLabelWithoutExtraIcons() async throws {
        let workspace = Workspace(preview: true)
        let chat = Chat(title: "Preview", role: .task, projectID: UUID(), areaID: UUID())
        for mode in ChatApprovalChoice.options(for: chat) {
            await workspace.chooseApprovalChoice(mode, for: chat, confirmed: true)
            for scheme in [ColorScheme.light, .dark] {
                for size in [13, 15, 20] {
                    let type = DesktopTypography(ui: size)
                    let menu = ApprovalMenu(workspace: workspace, chat: chat, model: nil)
                        .environment(\.desktopTypography, type)
                        .environment(\.colorScheme, scheme)
                    let image = try #require(ImageRenderer(content: menu).cgImage)
                    let label = Text(verbatim: L10n.text(mode.label)).font(type.uiFont(.body))
                    let text = try #require(ImageRenderer(content: label).cgImage)
                    #expect((11...13).contains(image.width - text.width))
                    #expect((28...36).contains(image.height))
                }
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_APPROVAL_RENDER"] != nil))
    func sendArrowFitsTheExistingControl() throws {
        #expect(ChatSendIcon.symbol == "arrow.up.to.line.compact")
        try #require(NSImage(systemSymbolName: ChatSendIcon.symbol, accessibilityDescription: nil) != nil)
        for size in [11, 13, 20] {
            let icon = ChatSendIcon().environment(\.desktopTypography, DesktopTypography(ui: size))
            let glyph = try #require(ImageRenderer(content: icon).cgImage)
            #expect((1..<32).contains(glyph.width) && (1..<32).contains(glyph.height))
            for disabled in [false, true] {
                let button = Button {} label: { icon }
                    .buttonStyle(ChatSendButtonStyle()).disabled(disabled)
                let image = try #require(ImageRenderer(content: button).cgImage)
                #expect(image.width == 32 && image.height == 32)
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_APPROVAL_RENDER"] != nil))
    func modelTruncatesBeforeTheToolbarWraps() throws {
        let chat = Chat(title: "Preview", role: .task, projectID: UUID(), areaID: UUID())
        for language in [AppLanguage.english, .simplifiedChinese] {
            for size in [13, 15, 20] {
                let type = DesktopTypography(ui: size)
                for mode in ChatApprovalChoice.options(for: chat) {
                    let title = L10n.lookup(mode.label.key, language: language)
                    let empty = L10n.lookup("Choose model", language: language)
                    for model in [empty, String(repeating: "gpt-example-standard-", count: 6)] {
                        let leading = HStack(spacing: 2) {
                            Image(systemName: "plus").frame(width: 30, height: 28)
                            ChatToolbarSelector(title: title) {}.fixedSize()
                        }
                        let modelButton = ChatToolbarSelector(title: model) {}
                        let toolbar = ChatComposerToolbar(minimumModelWidth: type.uiSize * 7.5) {
                            leading
                            modelButton
                            Button {} label: { ChatSendIcon() }
                                .buttonStyle(ChatSendButtonStyle())
                        }
                        .environment(\.desktopTypography, type)
                        // After removing the second icon, short titles can fit on
                        // one line even at 240 pt. Check both sides of the actual
                        // minimum with 32 pt for Send and two 4 pt gaps.
                        let leadingSize = NSHostingView(rootView: leading.environment(\.desktopTypography, type)).fittingSize
                        let modelSize = NSHostingView(rootView: modelButton.environment(\.desktopTypography, type)).fittingSize
                        let limit = Int(ceil(leadingSize.width + min(modelSize.width, type.uiSize * 7.5) + 40))
                        for width in [limit - 2, limit + 2, 240, 490, 712] {
                            let view = toolbar.frame(width: CGFloat(width))
                            let image = try #require(ImageRenderer(content: view).cgImage)
                            #expect(image.width == width)
                            #expect(image.height == (width < limit ? 64 : 32), "width \(width), line limit \(limit), \(title)")
                        }
                    }
                }
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_APPROVAL_RENDER"] != nil))
    func chatPaperUsesPointSpacingAndFadesBehindTheReadingColumn() throws {
        for theme in DesktopTheme.allCases {
            for dark in [false, true] {
                for scale in [CGFloat(1), 2] {
                    func contrast(increased: Bool) throws -> CGFloat {
                        let palette = theme.palette(dark: dark, increased: increased)
                        let view = ChatPaper(palette: palette)
                            .frame(width: 264, height: 224)
                            .environment(\.displayScale, scale)
                        let renderer = ImageRenderer(content: view)
                        renderer.scale = scale
                        let pixels = try #require(renderer.cgImage)
                        func sample(_ x: Int, _ y: Int = 112) throws -> CGFloat {
                            let color = try desktopSample(pixels, x: x * Int(scale), y: y * Int(scale))
                            #expect(color.alphaComponent == 1)
                            return color.redComponent
                        }
                        let edge = try sample(12), adjacent = try sample(36)
                        let center = try sample(132), bottom = try sample(12, 208)
                        let paper = try sample(24)
                        #expect(abs(paper - palette.chat.r) < 0.01)
                        #expect(dark ? edge > paper : edge < paper)
                        #expect(abs(edge - paper) > abs(adjacent - paper))
                        #expect(abs(adjacent - paper) > abs(center - paper))
                        #expect(abs(bottom - paper) < abs(edge - paper))
                        // Check the next 24 pt interval and its gap. Compare
                        // positions and contrast, not subpixel edge coverage.
                        let previous = try sample(12, 88)
                        let gap = try sample(12, 100)
                        #expect(abs(gap - paper) < 0.01)
                        #expect(dark ? previous > gap : previous < gap)
                        #expect(abs(previous - gap) > abs(center - paper))
                        return abs(edge - paper)
                    }
                    let regular = try contrast(increased: false)
                    let increased = try contrast(increased: true)
                    #expect(increased > 0 && increased < regular)
                }
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_APPROVAL_RENDER"] != nil))
    func collapsedAndAccessibilityBackgroundsStayUniformAndOpaque() throws {
        for theme in DesktopTheme.allCases {
            for scale in [CGFloat(1), 2] {
                for dark in [false, true] {
                    for (expanded, reduced, increased) in [(false, false, false), (true, true, false), (true, false, true)] {
                        let palette = theme.palette(dark: dark, increased: increased)
                        let background = DesktopNavigationBackground(expanded: expanded, reduceTransparency: reduced,
                                                                       palette: palette)
                        let renderer = ImageRenderer(content: background.frame(width: 264, height: 224))
                        renderer.scale = scale
                        let pixels = try #require(renderer.cgImage)
                        let center = try desktopSample(pixels, x: pixels.width / 2, y: pixels.height / 2)
                        let expected = expanded ? palette.sidebar : palette.surface
                        #expect(center.alphaComponent == 1)
                        #expect(abs(center.redComponent - expected.r) < 0.01)
                        #expect(abs(center.greenComponent - expected.g) < 0.01)
                        #expect(abs(center.blueComponent - expected.b) < 0.01)
                        for (x, y) in [(12, 112), (24, 112), (36, 112), (132, 208)] {
                            let pixel = try desktopSample(pixels, x: x * Int(scale), y: y * Int(scale))
                            #expect(pixel == center)
                        }
                    }
                }
            }
        }
    }
}

#if DEBUG
extension ApprovalMenuTests {
    private final class PaperWindow: NSWindow {
        override var occlusionState: NSWindow.OcclusionState { [.visible] }
    }

    private final class PaperHost<Content: View>: NSHostingView<Content> {
        private(set) var draws = 0
        private(set) var layouts = 0

        override func draw(_ dirtyRect: NSRect) {
            draws += 1
            super.draw(dirtyRect)
        }

        override func layout() {
            layouts += 1
            super.layout()
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_APPROVAL_RENDER"] != nil))
    func paperKeepsItsViewportCoordinatesAcrossDraftScrollAndReplyUpdates() async throws {
        _ = NSApplication.shared
        let workspace = Workspace(preview: true)
        let model = ModelProfile(name: "Test model", kind: .mock, endpoint: "", model: "paper-fixture")
        workspace.state = AppState()
        workspace.state.models = [model]
        let suite = "AidesDesktopTests.paper.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let size = CGSize(width: 960, height: 560)
        for dark in [false, true] {
            let theme: DesktopTheme = dark ? .blueprint : .study
            let blank = Chat(title: "Draft", role: .task)
            var chat = Chat(title: "Meeting notes", role: .task)
            chat.modelID = model.id
            chat.messages = (1...12).flatMap { index in
                [Message("Item \(index)", role: .user), Message("Reviewed item \(index).", role: .assistant)]
            }
            workspace.state.chats = [chat]
            func viewport(_ value: Chat) -> some View {
                let draft = ChatView.Composition(selectModel: { _ in }, send: { _, _, _, _ in
                    Issue.record("Unexpected submission from a paper test")
                })
                return ChatView(workspace: workspace, chat: value, draft: .constant(""),
                                draftAttachments: .constant([]), composition: value.messages.isEmpty ? draft : nil)
                    .id(value.id)
                    .frame(width: size.width, height: size.height)
                    .background { ChatPaper(palette: theme.palette(dark: dark)).equatable() }
                    .scrollContentBackground(.hidden)
                    .environment(\.desktopAccent, DesktopAccent(theme: theme))
                    .environment(\.colorScheme, dark ? .dark : .light)
                    .defaultAppStorage(defaults)
            }
            let host = PaperHost(rootView: viewport(blank))
            let window = PaperWindow(contentRect: .init(origin: .zero, size: size), styleMask: .titled,
                                     backing: .buffered, defer: false)
            window.contentView = host
            window.isReleasedWhenClosed = false
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            window.orderBack(nil)
            defer { window.close() }
            func capture(_ name: String) async throws -> [CGFloat] {
                try await Task.sleep(for: .milliseconds(180))
                host.layoutSubtreeIfNeeded()
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                if let path = ProcessInfo.processInfo.environment["AIDES_DESKTOP_RESTORE_PROOF"] {
                    let directory = URL(fileURLWithPath: path, isDirectory: true)
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    let png = try #require(bitmap.representation(using: .png, properties: [:]))
                    try png.write(to: directory.appending(path: "\(theme.rawValue)-\(name).png"))
                }
                // The right margin is outside the text, timeline and scroll bar.
                return try [924, 936, 900].map { x in
                    let point = bitmap.colorAt(x: x * bitmap.pixelsWide / 960, y: 112 * bitmap.pixelsHigh / 560)
                    return try #require(point?.usingColorSpace(.sRGB)).redComponent
                }
            }
            let paper = try await capture("draft")
            #expect(abs(paper[0] - paper[1]) > 0.02)
            host.rootView = viewport(chat)
            #expect(try await capture("chat") == paper)
            var views: [NSView] = [host]
            var scrolls: [NSScrollView] = []
            while let view = views.popLast() {
                if let scroll = view as? NSScrollView { scrolls.append(scroll) }
                views += view.subviews
            }
            let scroll = try #require(scrolls.first { ($0.documentView?.bounds.height ?? 0) > size.height })
            let clip = scroll.contentView
            let start = clip.bounds.minY
            clip.scroll(to: CGPoint(x: 0, y: start > 120 ? 13 : 193))
            scroll.reflectScrolledClipView(clip)
            #expect(try await capture("scrolled") == paper)
            #expect(abs(clip.bounds.minY - start) > 100)
            workspace.state.chats[0].messages.append(Message("The review is complete.", role: .assistant))
            host.rootView = viewport(workspace.state.chats[0])
            #expect(try await capture("updated") == paper)
            #expect(workspace.state.metrics.requests == 0)
            if !dark {
                // Observe one idle interval without forcing display. AppKit may coalesce
                // callbacks or skip drawing an invisible window, so report raw counts only.
                let before = (draw: host.draws, layout: host.layouts)
                let idle = ContinuousClock.now
                try await Task.sleep(for: .milliseconds(300))
                print("Paper host idle \(idle.duration(to: .now)): draws \(host.draws - before.draw), "
                      + "layouts \(host.layouts - before.layout), counts before interval \(before)")
            }
        }
    }

    enum Scenario: CaseIterable, Sendable { case existing, draft, draftConflict, changedBeforeSend }

    @Test(.timeLimit(.minutes(1)), arguments: Scenario.allCases)
    func reviewIsSavedBeforeTheFirstMessage(_ scenario: Scenario) async throws {
        let device = UUID()
        let chat = Chat(title: "Synthetic", role: .task, projectID: UUID(), areaID: UUID())
        let model = ModelProfile(name: "Synthetic", kind: .mock, endpoint: "", model: "context-fixture")
        var state = AppState()
        state.models = [model]
        state.inputPolicyVersion = AppState.currentInputPolicy
        state.chats = [chat]
        let peer = ApprovalPeer(state: state, reject: scenario == .draftConflict)
        ApprovalTransport.peers[device] = peer
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ApprovalTransport.self]
        let session = URLSession(configuration: configuration)
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
        defer {
            workspace.stopTestPeer()
            session.invalidateAndCancel()
            ApprovalTransport.peers[device] = nil
        }
        if scenario != .existing { state.chats = [] }
        try await ServerClient.$testSession.withValue(session) {
            let cursor = SyncCursor(workspaceID: UUID(), generation: UUID(), position: 0)
            try workspace.activateTestPeer(.init(state: state, cursor: cursor, progress: []), device: device)
            workspace.files.stop()
            #expect(workspace.approvalChoice(for: chat) == .project)
            await workspace.chooseApprovalChoice(.mode(.ask), for: chat)
            let seen = workspace.submissionApproval(for: chat)
            if scenario != .existing {
                #expect(peer.posts.isEmpty)
                workspace.state.chats = [chat] // Creation response before first submit.
                if scenario == .changedBeforeSend {
                    workspace.state.chats[0].approval = ApprovalSetting(.ask, followsProjectAccess: true)
                }
            } else {
                #expect(peer.posts == ["approval"])
            }
            workspace.chatRoutesSeen[chat.id] = ChatModelRoute(model, in: state)
            let sent = await workspace.send("Edit daily.md", in: chat.id, modelID: model.id,
                                            approveCloud: false, draftID: scenario == .existing ? nil : chat.id,
                                            approval: seen)
            if scenario == .changedBeforeSend {
                #expect(!sent && workspace.error != nil && peer.posts.isEmpty)
                #expect(workspace.draftApprovals[chat.id] == .ask)
            } else if scenario == .draftConflict {
                #expect(!sent && workspace.error != nil)
                #expect(peer.posts == ["approval"])
                #expect(workspace.draftApprovals[chat.id] == .ask)
            } else {
                #expect(sent && peer.posts == ["approval", "messages"])
                #expect(workspace.state.chats.first?.approval?.mode == .ask)
                #expect(peer.expectedApproval != nil && peer.expectedApproval == peer.state.chats[0].approval?.version)
                #expect(workspace.draftApprovals[chat.id] == nil)
            }
        }
    }
}

@MainActor
private final class ApprovalPeer {
    var state: AppState
    var expectedApproval: UUID?
    let reject: Bool
    var posts = [String]()
    init(state: AppState, reject: Bool) { self.state = state; self.reject = reject }
}

/// Capture only chat mutations in an isolated session. Other client polls
/// stay pending until teardown. The real service policy is tested separately.
private final class ApprovalTransport: URLProtocol, @unchecked Sendable {
    @MainActor static var peers = [UUID: ApprovalPeer]()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    private struct Delivery: Sendable {
        let transport: ApprovalTransport
        @MainActor func run() { transport.deliver() }
    }

    override func startLoading() {
        let delivery = Delivery(transport: self)
        Task { @MainActor in delivery.run() }
    }

    @MainActor private func deliver() {
        guard let url = request.url, request.httpMethod == "POST", let host = url.host,
              host.hasSuffix(".example.invalid"), let device = UUID(uuidString: String(host.prefix(36))),
              let peer = Self.peers[device], let chat = peer.state.chats.first,
              url.path.hasPrefix("/api/v1/chats/" + chat.id.uuidString + "/") else { return }
        do {
            peer.posts.append(url.lastPathComponent)
            if url.lastPathComponent == "approval" {
                let change = try JSONDecoder().decode(ChangeApproval.self, from: body())
                guard change.mode == .ask, change.previous == nil, change.followsProjectAccess == nil,
                      !change.confirmed else { throw ServerError.invalidResponse }
                peer.state.chats[0].approval = ApprovalSetting(change.mode)
            } else if url.lastPathComponent == "messages" {
                struct Submission: Decodable { let expectedApproval: UUID? }
                let payload = try desktopMessagePayload(body(), action: url.lastPathComponent)
                peer.expectedApproval = try JSONDecoder().decode(Submission.self, from: payload).expectedApproval
            }
            peer.state.revision += 1
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .custom { date, encoder in
                let formatter = ISO8601DateFormatter()
                formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                var box = encoder.singleValueContainer()
                try box.encode(formatter.string(from: date))
            }
            let data = try peer.reject ? encoder.encode(["reason": "Conflict"]) : encoder.encode(peer.state)
            guard let reply = HTTPURLResponse(url: url, statusCode: peer.reject ? 409 : 200,
                                              httpVersion: nil, headerFields: nil) else { throw ServerError.invalidResponse }
            client?.urlProtocol(self, didReceive: reply, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    private func body() throws -> Data {
        if let bytes = request.httpBody { return bytes }
        guard let stream = request.httpBodyStream else { throw ServerError.invalidResponse }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 512)
        while data.count < 4096 {
            let count = stream.read(&buffer, maxLength: 512)
            if count == 0 { return data }
            guard count > 0 else { throw ServerError.invalidResponse }
            data.append(contentsOf: buffer.prefix(count))
        }
        throw ServerError.invalidResponse
    }
}
#endif
