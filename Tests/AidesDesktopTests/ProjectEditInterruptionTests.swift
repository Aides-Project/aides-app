#if DEBUG
import AidesCore
import AppKit
import Testing
@testable import AidesDesktop

@MainActor struct ProjectEditInterruptionTests {
    @Test func interruptionsAreDistinctFromReviewAndNeverEchoProviderErrors() throws {
        let chat = UUID(), origin = UUID(), run = UUID()
        var task = RunSummary(title: "Edit", chatID: chat, id: run, inputMessageID: origin)
        task.hasOperations = true
        task.projectEditReview = false
        task.status = .waiting
        func event(_ reason: ProgressReason) -> TaskProgress {
            TaskProgress(workspaceID: UUID(), taskID: run, chatID: chat, originMessageID: origin, sequence: 4,
                         status: .waiting, phase: .waiting, verified: 0, missing: 0, reason: reason, date: .now)
        }
        #expect(task.editInterruption(event: event(.deliveryUnknown)) == .unconfirmed)
        #expect(task.editInterruption(event: event(.approvalChanged)) == .review)
        #expect(task.editInterruption(event: event(.invalidCheckpoint)) == .review)
        task.error = ProjectEditPlanningIssue.size.rawValue
        #expect(task.editInterruption(event: event(.approvalChanged)) == .planning(.size))
        task.error = ProjectEditPlanningIssue.size.rawValue + " /private/never-show"
        let interruption = try #require(task.editInterruption(event: nil))
        #expect(interruption == .interrupted)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let localization = DesktopLocalization(preferences: defaults)
        DesktopLocalization.$shared.withValue(localization) {
            for language in [AppLanguage.english, .simplifiedChinese] {
                localization.language = language
                #expect(!interruption.guidance.contains("never-show"))
                #expect(interruption.guidance.contains(language == .english ? "model" : "模型"))
                #expect(EditInterruption.unconfirmed.guidance.contains(language == .english ? "usage" : "用量"))
                #expect(EditInterruption.planning(.size).guidance.contains(language == .english ? "files" : "文件"))
            }
        }
        task.hasOperationDetails = true
        #expect(task.editInterruption(event: nil) == nil)
        task.hasOperationDetails = nil
        var check = event(.interrupted)
        check.operation = .validate
        #expect(task.editInterruption(event: check) == nil)
        task.projectEditReview = true
        #expect(task.editInterruption(event: nil) == nil)
        task.projectEditReview = nil
        #expect(task.editInterruption(event: nil) == nil)
        task.projectEditReview = false
        task.status = .failed
        #expect(task.editInterruption(event: nil) == .interrupted)
        for status in [WorkStatus.queued, .running, .completed, .cancelled] {
            task.status = status
            #expect(task.editInterruption(event: nil) == nil)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_EDIT_SUMMARY_WINDOWS"] != nil),
          .timeLimit(.minutes(1)))
    func recheckReadsSameRunAndCancellationDoesNotReplayOrHideWrites() async throws {
        let folder = try #require(ProcessInfo.processInfo.environment["AIDES_EDIT_SUMMARY_WINDOWS"])
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [InterruptedEditTransport.self]
        let transport = URLSession(configuration: config)
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([], session: { .interactive }, permits: { _, _ in false }) }
        defer {
            workspace.stopTestPeer()
            transport.invalidateAndCancel()
            InterruptedEditTransport.cancelled = nil
        }
        let f = InterruptedEditTransport.fixture
        var state = AppState()
        state.areas = [Area(id: f.area, name: "Reading", icon: .book, sortOrder: 0)]
        state.projects = [Project(name: "Reading log", areaID: f.area, id: f.project)]
        var chat = Chat(title: "Reading", role: .task, projectID: f.project, areaID: f.area, id: f.chat)
        // This peer's ISO 8601 response carries whole seconds. Start with the
        // same precision so we can compare the entire message after cancel.
        let input = Message("Update the report.", role: .user, now: Date(timeIntervalSince1970: 1_700_000_000))
        chat.messages = [input]
        state.chats = [chat]
        var task = RunSummary(title: "Edit", chatID: chat.id, id: f.run, inputMessageID: input.id)
        task.hasOperations = true
        task.projectEditReview = false
        task.status = .waiting
        state.tasks = [task]
        let cursor = SyncCursor(workspaceID: UUID(), generation: UUID(), position: 0)
        InterruptedEditTransport.calls = []
        try ServerClient.$testSession.withValue(transport) {
            let client = try ServerClient(endpoint: ServerEndpoint("https://127.0.0.1:41974"),
                                          credential: .init(token: "synthetic", deviceID: UUID()))
            try workspace.activateLoopbackPeer(.init(state: state, cursor: cursor, progress: []), using: client, local: false)
        }
        workspace.files.board.profiles = [.init(f.target, alias: "Studio", enabled: false)]
        state.tasks[0].status = .cancelled
        state.revision += 1
        InterruptedEditTransport.cancelled = state
        let view = ChatTimelineFixture(workspace: workspace, chat: chat, width: 478, height: 820, dark: true)
        defer { view.window.close() }
        try await view.waitForElement { $0.accessibilityIdentifier?() == "project-edit-interruption" }
        try await view.press("project-edit-recheck")
        try await view.waitForElement { $0.accessibilityIdentifier?() == "chat-project-edits" }
        #expect(InterruptedEditTransport.calls == ["GET edit-results", "GET edit-results"])
        try view.capture(to: URL(fileURLWithPath: folder).appending(path: "interrupted-peer.png"))
        try await view.press("project-edit-cancel")
        try await view.settle { workspace.state.tasks.first?.status == .cancelled }
        try await view.waitForElement { $0.accessibilityIdentifier?() == "chat-project-edits" }
        #expect(InterruptedEditTransport.calls.filter { $0.hasPrefix("POST") } == ["POST cancel"])
        #expect(workspace.state.tasks.first?.id == f.run)
        #expect(workspace.state.tasks.first?.inputMessageID == input.id)
        #expect(workspace.state.chats.first?.messages == [input])
    }
}

/// No request escapes this fixture. Initially the edited file has no visible
/// receipt. A subsequent read recovers one without repeating the edit.
private final class InterruptedEditTransport: URLProtocol, @unchecked Sendable {
    static let fixture = EditActionFixture()
    static let result = fixture.result([fixture.item()])
    @MainActor static var cancelled: AppState?
    @MainActor static var calls: [String] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    private struct Delivery: Sendable {
        let transport: InterruptedEditTransport
        @MainActor func run() { transport.deliver() }
    }

    override func startLoading() {
        let delivery = Delivery(transport: self)
        Task { @MainActor in delivery.run() }
    }

    @MainActor private func deliver() {
        guard let url = request.url, url.host == "127.0.0.1",
              request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic",
              let method = request.httpMethod else { return }
        let prefix = "/api/v1/tasks/\(Self.fixture.run)/"
        guard url.path.hasPrefix(prefix) else { return }
        let call = method + " " + String(url.path.dropFirst(prefix.count))
        Self.calls.append(call)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        do {
            let data: Data
            let missing = Self.calls.count == 1
            switch call {
            case "GET edit-results":
                data = missing ? Data() : try encoder.encode(Self.result)
            case "POST cancel":
                data = try encoder.encode(Self.cancelled)
            default:
                Issue.record("Unexpected request in interrupted run")
                throw ServerError.invalidResponse
            }
            let headers = [ProjectEditProtocol.header: ProjectEditProtocol.version]
            guard let response = HTTPURLResponse(url: url, statusCode: missing ? 404 : 200,
                                                  httpVersion: nil, headerFields: headers)
            else { throw ServerError.invalidResponse }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
}
#endif
