#if DEBUG
import AidesCore
import AppKit
import Testing
@testable import AidesDesktop

/// The test only drives its own invisible chat window. No service binary,
/// real pairing, network, model or terminal participates in the decision.
@MainActor @Suite(.serialized)
struct AgentActionReviewWindowTests {
    enum Scenario: CaseIterable {
        case decline, withdrawn, pairedRemote, hostReviewsPeer, thirdReviewer, revokedRequester, changedRequest, missingProof
        case interruptedCheck, changedAfterInterruption, revokedAfterInterruption, lostPostReply

        var local: Bool { self == .decline || self == .withdrawn || self == .hostReviewsPeer }
        var approve: Bool { self != .decline }
    }

    @Test(arguments: Scenario.allCases)
    func reviewWithoutLegacyToolSelection(_ scenario: Scenario) async throws {
        try #require(ProcessInfo.processInfo.environment["AIDES_CHAT_TIMELINE_LIVE"] != "1")
        try #require(Bundle.main.url(forResource: "aides-service", withExtension: nil) == nil)
        let host = PairedDevice(name: "Studio-186")
        let peer = PairedDevice(name: "Notebook-224")
        let third = PairedDevice(name: "Review-593")
        let otherReviewer = [.thirdReviewer, .revokedRequester, .revokedAfterInterruption].contains(scenario)
        let device = scenario.local ? host.id : otherReviewer ? third.id : peer.id
        let requester = scenario == .decline || scenario == .withdrawn ? host.id : peer.id
        let cursor = SyncCursor(workspaceID: UUID(), generation: UUID(), position: 0)
        let model = ModelProfile(name: "Fixture", kind: .mlx, endpoint: "", model: "fixture", downloadAvailable: true)
        let message = Message("Inspect the example", role: .user)
        var chat = Chat(title: "Fixture", role: .task)
        chat.modelID = model.id
        chat.messages = [message]
        var run = RunSummary(title: "Fixture", chatID: chat.id, modelID: model.id, inputMessageID: message.id)
        run.status = .running
        run.followUpAttemptID = UUID()
        run.agentActionReview = true
        run.agentWeb = false
        run.agentTerminal = false
        var state = AppState()
        state.inputPolicyVersion = AppState.currentInputPolicy
        state.models = [model]
        state.chats = [chat]
        state.tasks = [run]
        state.devices = [host, peer, third]
        let offer = AgentToolOffer(host: host.id, account: scenario.local ? NSUserName() : "fixture-executor",
                                   searchProvider: "fixture",
                                   workspace: cursor.workspaceID)
        let prompt = AgentActionPrompt(task: run.id, action: "terminal_start", value: "FIXTURE-ONLY-862",
                                       offset: nil, offer: offer, modelID: model.id,
                                       requester: requester, attempt: run.followUpAttemptID)
        let receiver = ReviewReceiver(prompt, allow: scenario.approve && scenario != .interruptedCheck)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ReviewTransport.self]
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        let session = URLSession(configuration: configuration)
        ReviewTransport.receiver = receiver
        defer { ReviewTransport.receiver = nil; session.invalidateAndCancel() }
        let store = WorkspaceConnectionStore(directory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
        let fixture = LocalPairingFixture(store: store, credential: nil) { _, _ in
            receiver.localCalls += 1
            throw ServerError.invalidResponse
        }
        try await LocalPairingFixture.$current.withValue(fixture) {
            try await ServerClient.$testSession.withValue(session) {
                let workspace = Workspace()
                workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
                defer { workspace.stopTestPeer() }
                let client = try ServerClient(endpoint: ServerEndpoint("https://127.0.0.1:51463"),
                                              credential: .init(token: "synthetic", deviceID: device))
                try workspace.activateLoopbackPeer(.init(state: state, cursor: cursor, progress: []),
                                                   using: client, local: scenario.local)
                workspace.files.stop()
                var profile = DeviceProfile(host.id, alias: "")
                profile.verifiedHost = true
                workspace.files.board.host = host.id
                workspace.files.board.profiles = [profile]
                if scenario == .thirdReviewer {
                    let previous = ChatTimelineFixture(workspace: workspace, chat: chat)
                    defer { previous.window.close() }
                    try await previous.waitForElement { _ in previous.window.attachedSheet != nil }
                    workspace.state.chats = []
                    try await previous.settle { previous.window.attachedSheet == nil }
                    #expect(receiver.decisions.isEmpty)
                }
                workspace.state.chats = [chat]
                let view = ChatTimelineFixture(workspace: workspace, chat: chat)
                defer { view.window.close() }
                try await view.settle { !view.find(ComposerTextView.self).isEmpty }
                try #require(workspace.turnSelections[chat.id] == nil)
                try await view.waitForElement { _ in view.window.attachedSheet != nil }
                try await view.settle { decisionButton(view.window, allow: scenario.approve) != nil }
                try await view.settle { showsFullRequest(prompt.value, in: view.window) }
                try #require(receiver.reads > 0 && receiver.decisions.isEmpty)
                if requester != host.id {
                    try await view.settle {
                        showsLabel(host.name, in: view.window) && showsLabel(peer.name, in: view.window)
                    }
                }
                switch scenario {
                case .withdrawn:
                    workspace.state.tasks[0].agentActionReview = false
                case .revokedRequester:
                    workspace.state.devices.removeAll { $0.id == requester }
                case .interruptedCheck, .changedAfterInterruption, .revokedAfterInterruption, .lostPostReply:
                    try await interruptedDecision(scenario, view: view, workspace: workspace, receiver: receiver)
                default:
                    let reads = receiver.reads
                    receiver.changeOnRefresh = scenario == .changedRequest
                    receiver.omitProof = scenario == .missingProof
                    let button = try #require(decisionButton(view.window, allow: scenario.approve))
                    try #require(button.accessibilityPerformPress?() == true)
                    try await view.settle { receiver.reads > reads }
                    if scenario == .missingProof {
                        try await view.settle { workspace.error != nil }
                    } else if scenario != .changedRequest {
                        try await view.settle { !receiver.decisions.isEmpty }
                        #expect(receiver.decisions == [prompt.id])
                    }
                }
                try await view.settle { view.window.attachedSheet == nil }
                if [.withdrawn, .revokedRequester, .changedRequest, .missingProof].contains(scenario) {
                    #expect(receiver.decisions.isEmpty)
                }
                #expect(receiver.localCalls == 0 && receiver.unexpectedPosts == 0)
            }
        }
    }

    private func interruptedDecision(_ scenario: Scenario, view: ChatTimelineFixture,
                                     workspace: Workspace, receiver: ReviewReceiver) async throws {
        // Hold a real, valid polling response until the click's fresh GET (or POST) fails.
        receiver.holdNextRead = true
        try await view.settle { receiver.held != nil }
        let allow = try #require(decisionButton(view.window, allow: true))
        let reads = receiver.reads
        receiver.interruptRead = scenario != .lostPostReply
        receiver.losePostReply = scenario == .lostPostReply
        try #require(allow.accessibilityPerformPress?() == true)
        try await view.settle { workspace.error != nil && view.window.attachedSheet == nil }
        #expect(receiver.reads == reads + 1)
        let expected = scenario == .lostPostReply ? [receiver.prompt.id] : []
        #expect(receiver.decisions == expected)
        workspace.error = nil
        if scenario == .revokedAfterInterruption {
            workspace.state.devices.removeAll { $0.id == receiver.prompt.requester }
        }
        receiver.changeValue = scenario == .changedAfterInterruption
        receiver.omitProof = scenario == .interruptedCheck
        receiver.holdNextRead = true
        try receiver.releaseRead()
        try await view.settle { receiver.held != nil }
        #expect(view.window.attachedSheet == nil, "The pre-click GET must not restore a decision")
        receiver.omitProof = false
        receiver.holdNextRead = scenario == .interruptedCheck || scenario == .lostPostReply
        try receiver.releaseRead()
        if receiver.holdNextRead {
            try await view.settle { receiver.held != nil }
            #expect(view.window.attachedSheet == nil, "Missing tickets and already posted IDs stay hidden")
            try receiver.releaseRead()
        }
        if scenario == .interruptedCheck {
            try await view.settle { showsFullRequest(receiver.prompt.value, in: view.window) }
            try #require(receiver.decisions.isEmpty)
            // The new choice must win, not the earlier Allow.
            let decline = try #require(decisionButton(view.window, allow: false))
            try #require(decline.accessibilityPerformPress?() == true)
            try await view.settle { receiver.decisions == [receiver.prompt.id] }
        } else {
            try await view.settle()
            #expect(view.window.attachedSheet == nil)
            #expect(receiver.decisions == expected)
        }
    }

    private func decisionButton(_ window: NSWindow, allow: Bool) -> AnyObject? {
        // A containing SwiftUI stack can propagate its identifier to its controls.
        let label = allow ? ccText("Allow this step only", "仅允许本步") : ccText("Decline this step", "拒绝本步")
        let identifier = allow ? "chat-agent-action-allow" : "chat-agent-action-decline"
        return sheetItems(window).first { item in
            item.accessibilityRole?() == .button && item.isAccessibilityEnabled?() != false &&
                (item.accessibilityIdentifier?() == identifier ||
                 item.accessibilityLabel?() == label || item.accessibilityTitle?() == label)
        }
    }

    private func showsLabel(_ text: String, in window: NSWindow) -> Bool {
        sheetText(in: window) { $0?.contains(text) == true }
    }

    private func showsFullRequest(_ request: String, in window: NSWindow) -> Bool {
        sheetText(in: window) { $0?.utf8.elementsEqual(request.utf8) == true }
    }

    private func sheetText(in window: NSWindow, matches: (String?) -> Bool) -> Bool {
        for item in sheetItems(window) {
            if matches(item.accessibilityLabel?()) || matches(item.accessibilityTitle?()) { return true }
            // SwiftUI static text can expose AXValue without adopting NSAccessibilityProtocol.
            if item.accessibilityRole?() == .staticText, matches(item.accessibilityValue?() as String?) { return true }
            let value = (item as? NSAccessibilityProtocol)?.accessibilityValue()
            if matches(value as? String) || matches((value as? NSAttributedString)?.string) { return true }
        }
        // Selectable text may instead be a native text view inside the sheet's scroll view.
        guard let content = window.attachedSheet?.contentView else { return false }
        var views = [content]
        while let view = views.popLast() {
            if view.isHidden { continue }
            if matches((view as? NSTextView)?.string) || matches((view as? NSTextField)?.stringValue) { return true }
            views += view.subviews
        }
        return false
    }

    private func sheetItems(_ window: NSWindow) -> [AnyObject] {
        guard let sheet = window.attachedSheet, let content = sheet.contentView else { return [] }
        sheet.alphaValue = 0
        content.layoutSubtreeIfNeeded()
        _ = content.accessibilityHitTest(sheet.convertPoint(toScreen: .init(x: 22, y: 22)))
        var pending: [AnyObject] = [content], seen = Set<ObjectIdentifier>(), result: [AnyObject] = []
        while let item = pending.popLast(), seen.count < 1_000 {
            guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
            result.append(item)
            pending += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
        }
        return result
    }
}

@MainActor private final class ReviewReceiver {
    let prompt: AgentActionPrompt
    let allow: Bool
    var proof: String { String(repeating: "a", count: 63) + String(reads % 16, radix: 16) }
    var reads = 0
    var localCalls = 0
    var changeOnRefresh = false
    var omitProof = false
    var changeValue = false
    var interruptRead = false
    var losePostReply = false
    var holdNextRead = false
    var held: (() -> Void)?
    var decisions: [UUID] = []
    var unexpectedPosts = 0

    init(_ prompt: AgentActionPrompt, allow: Bool) {
        self.prompt = prompt
        self.allow = allow
    }

    func releaseRead() throws {
        let send = try #require(held)
        held = nil
        send()
    }
}

private final class ReviewTransport: URLProtocol, @unchecked Sendable {
    @MainActor static weak var receiver: ReviewReceiver?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    private struct Captured: Sendable {
        let request: ReviewTransport
        @MainActor func send() {
            do { try request.deliver() }
            catch { request.client?.urlProtocol(request, didFailWithError: error) }
        }
    }
    override func startLoading() {
        let captured = Captured(request: self)
        Task { @MainActor in captured.send() }
    }

    @MainActor private func deliver() throws {
        guard let host = Self.receiver, let url = request.url, url.scheme == "https",
              url.host == "127.0.0.1", url.port == 51463,
              request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic"
        else { throw ServerError.invalidAddress }
        if request.httpMethod == "GET", ["/api/v1/sync/changes", "/api/v1/reply-preview"].contains(url.path) {
            return // Keep only these two workspace subscriptions pending until teardown.
        }
        let route = "/api/v1/tasks/\(host.prompt.task.uuidString)/tool-review"
        if request.httpMethod == "POST" {
            host.unexpectedPosts += 1
            guard url.path == route, url.query == nil, host.decisions.isEmpty,
                  let fields = try JSONSerialization.jsonObject(with: body()) as? [String: Any],
                  Set(fields.keys) == ["id", "allow", "proof"],
                  fields["id"] as? String == host.prompt.id.uuidString,
                  fields["allow"] as? Bool == host.allow, fields["proof"] as? String == host.proof
            else { throw ServerError.invalidResponse }
            host.unexpectedPosts -= 1
            host.decisions.append(host.prompt.id)
            if host.losePostReply { throw URLError(.timedOut) }
        } else if request.httpMethod == "GET", url.path == route, url.query == nil {
            host.reads += 1
            if host.interruptRead {
                host.interruptRead = false
                throw URLError(.timedOut)
            }
        } else { throw ServerError.invalidAddress }
        var prompt = host.prompt
        if host.changeOnRefresh { prompt.requester = prompt.offer.host }
        let pending = host.decisions.isEmpty || host.losePostReply
        let state = AgentActionReviewState(pending: pending ? prompt : nil,
                                           proof: host.omitProof || !pending ? nil : host.proof)
        var data = try JSONEncoder().encode(state)
        if host.changeValue {
            data = Data(String(decoding: data, as: UTF8.self)
                .replacingOccurrences(of: prompt.value, with: "CHANGED-FIXTURE").utf8)
        }
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
        else { throw ServerError.invalidResponse }
        let send = { [self, data] in
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }
        if host.holdNextRead, request.httpMethod == "GET" {
            host.holdNextRead = false
            host.held = send
        } else { send() }
    }

    private func body() throws -> Data {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { throw ServerError.invalidResponse }
        stream.open()
        defer { stream.close() }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 512)
        while data.count < 2048 {
            let count = stream.read(&buffer, maxLength: 512)
            if count == 0 { return data }
            guard count > 0 else { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        throw ServerError.invalidResponse
    }
}
#endif
