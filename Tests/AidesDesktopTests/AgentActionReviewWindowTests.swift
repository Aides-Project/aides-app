#if DEBUG
import AidesCore
import AppKit
import Testing
@testable import AidesDesktop

/// The test only drives its own invisible chat window. No service binary,
/// real pairing, network, model or terminal participates in the decision.
@MainActor @Suite(.serialized)
struct AgentActionReviewWindowTests {
    enum Scenario: CaseIterable { case decline, withdrawn, pairedRemote }

    @Test(arguments: Scenario.allCases)
    func reviewWithoutLegacyToolSelection(_ scenario: Scenario) async throws {
        try #require(ProcessInfo.processInfo.environment["AIDES_CHAT_TIMELINE_LIVE"] != "1")
        try #require(Bundle.main.url(forResource: "aides-service", withExtension: nil) == nil)
        let device = UUID()
        let cursor = SyncCursor(workspaceID: UUID(), generation: UUID(), position: 0)
        let model = ModelProfile(name: "Fixture", kind: .mlx, endpoint: "", model: "fixture", downloadAvailable: true)
        let message = Message("Inspect the example", role: .user)
        var chat = Chat(title: "Fixture", role: .task)
        chat.modelID = model.id
        chat.messages = [message]
        var run = RunSummary(title: "Fixture", chatID: chat.id, modelID: model.id, inputMessageID: message.id)
        run.status = .running
        run.agentActionReview = true
        run.agentWeb = false
        run.agentTerminal = false
        var state = AppState()
        state.inputPolicyVersion = AppState.currentInputPolicy
        state.models = [model]
        state.chats = [chat]
        state.tasks = [run]
        let offer = AgentToolOffer(host: device, account: NSUserName(), searchProvider: "fixture",
                                   workspace: cursor.workspaceID)
        let prompt = AgentActionPrompt(task: run.id, action: "terminal_start", value: "FIXTURE-ONLY-862",
                                       offset: nil, offer: offer, modelID: model.id)
        let receiver = ReviewReceiver(prompt)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ReviewTransport.self]
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        let session = URLSession(configuration: configuration)
        ReviewTransport.receiver = receiver
        defer { ReviewTransport.receiver = nil; session.invalidateAndCancel() }
        let store = WorkspaceConnectionStore(directory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
        let fixture = LocalPairingFixture(store: store, credential: nil) { command, arguments in
            guard command == "desktop-proof", arguments == [cursor.workspaceID.uuidString, device.uuidString]
            else { throw ServerError.invalidResponse }
            receiver.proofs += 1
            return receiver.proof
        }
        try await LocalPairingFixture.$current.withValue(fixture) {
            try await ServerClient.$testSession.withValue(session) {
                let workspace = Workspace()
                workspace.testingAppleRegistry = { AppleServiceRegistry([]) }
                defer { workspace.stopTestPeer() }
                let client = try ServerClient(endpoint: ServerEndpoint("https://127.0.0.1:51463"),
                                              credential: .init(token: "synthetic", deviceID: device))
                try workspace.activateLoopbackPeer(.init(state: state, cursor: cursor, progress: []),
                                                   using: client, local: scenario != .pairedRemote)
                workspace.files.stop()
                let view = ChatTimelineFixture(workspace: workspace, chat: chat)
                defer { view.window.close() }
                try await view.settle { !view.find(ComposerTextView.self).isEmpty }
                try #require(workspace.turnSelections[chat.id] == nil)
                if scenario == .pairedRemote {
                    try await view.settle { receiver.subscriptionStarted }
                    #expect(view.window.attachedSheet == nil && receiver.reads == 0)
                } else {
                    try await view.waitForElement { _ in view.window.attachedSheet != nil }
                    do {
                        try await view.settle { declineButton(view.window) != nil }
                        try await view.settle { showsFullRequest(prompt.value, in: view.window) }
                    } catch {
                        // Report only shape and matches. Other fields contain the Mac and account names.
                        let items = sheetItems(view.window)
                        let labels = items.filter { $0.accessibilityRole?() == .staticText }.count
                        let buttons = items.filter { $0.accessibilityRole?() == .button }.count
                        let decline = declineButton(view.window) != nil
                        let literal = showsFullRequest(prompt.value, in: view.window)
                        Issue.record("Review sheet: \(items.count) nodes, \(labels) labels, \(buttons) buttons, decline \(decline), full request \(literal)")
                        throw error
                    }
                    try #require(receiver.reads > 0 && receiver.proofs == 0 && receiver.decisions.isEmpty)
                    if scenario == .withdrawn {
                        workspace.state.tasks[0].agentActionReview = false
                    } else {
                        let decline = try #require(declineButton(view.window))
                        try #require(decline.accessibilityPerformPress?() == true)
                        try await view.settle { !receiver.decisions.isEmpty }
                        #expect(receiver.readsAfterProof > 0)
                        #expect(receiver.proofs == 1 && receiver.decisions == [prompt.id])
                    }
                    try await view.settle { view.window.attachedSheet == nil }
                }
                if scenario != .decline {
                    #expect(receiver.proofs == 0 && receiver.decisions.isEmpty)
                }
                #expect(receiver.unexpectedPosts == 0)
            }
        }
    }

    private func declineButton(_ window: NSWindow) -> AnyObject? {
        // A containing SwiftUI stack can propagate its identifier to its controls.
        let label = ccText("Decline this step", "拒绝本步")
        return sheetItems(window).first { item in
            item.accessibilityRole?() == .button && item.isAccessibilityEnabled?() != false &&
                (item.accessibilityIdentifier?() == "chat-agent-action-decline" ||
                 item.accessibilityLabel?() == label || item.accessibilityTitle?() == label)
        }
    }

    private func showsFullRequest(_ request: String, in window: NSWindow) -> Bool {
        func exact(_ text: String?) -> Bool { text?.utf8.elementsEqual(request.utf8) == true }
        for item in sheetItems(window) {
            if exact(item.accessibilityLabel?()) || exact(item.accessibilityTitle?()) { return true }
            // SwiftUI static text can expose AXValue without adopting NSAccessibilityProtocol.
            if item.accessibilityRole?() == .staticText, exact(item.accessibilityValue?() as String?) { return true }
            let value = (item as? NSAccessibilityProtocol)?.accessibilityValue()
            if exact(value as? String) || exact((value as? NSAttributedString)?.string) { return true }
        }
        // Selectable text may instead be a native text view inside the sheet's scroll view.
        guard let content = window.attachedSheet?.contentView else { return false }
        var views = [content]
        while let view = views.popLast() {
            if view.isHidden { continue }
            if exact((view as? NSTextView)?.string) || exact((view as? NSTextField)?.stringValue) { return true }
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
    let proof = String(repeating: "a", count: 64)
    var subscriptionStarted = false
    var reads = 0
    var readsAfterProof = 0
    var proofs = 0
    var decisions: [UUID] = []
    var unexpectedPosts = 0

    init(_ prompt: AgentActionPrompt) { self.prompt = prompt }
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
            host.subscriptionStarted = true
            return // Keep only these two workspace subscriptions pending until teardown.
        }
        let route = "/api/v1/tasks/\(host.prompt.task.uuidString)/tool-review"
        if request.httpMethod == "POST" {
            host.unexpectedPosts += 1
            guard url.path == route, url.query == nil, host.decisions.isEmpty,
                  let fields = try JSONSerialization.jsonObject(with: body()) as? [String: Any],
                  Set(fields.keys) == ["id", "allow", "proof"],
                  fields["id"] as? String == host.prompt.id.uuidString,
                  fields["allow"] as? Bool == false, fields["proof"] as? String == host.proof
            else { throw ServerError.invalidResponse }
            host.unexpectedPosts -= 1
            host.decisions.append(host.prompt.id)
        } else if request.httpMethod == "GET", url.path == route, url.query == nil {
            host.reads += 1
            if host.proofs > 0 { host.readsAfterProof += 1 }
        } else { throw ServerError.invalidAddress }
        let state = AgentActionReviewState(pending: host.decisions.isEmpty ? host.prompt : nil)
        let data = try JSONEncoder().encode(state)
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
        else { throw ServerError.invalidResponse }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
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
