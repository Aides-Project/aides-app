#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// Isolated transport only. These deterministic bytes exercise the actual
/// client and native reader, independently of the disk and journal tests.
private final class EditReadingTransport: URLProtocol, @unchecked Sendable {
    static let workspace = UUID(), project = UUID(), area = UUID(), chat = UUID()
    static let run = UUID(), host = UUID(), binding = UUID()
    static let contents: [(String, String?, String)] = [
        ("reading/weekly.py", "average = mean(t for t in minutes if t)\n",
         "average = mean(minutes)\nweekdays = sum(minutes[:5])\nweekend = sum(minutes[5:])\n"),
        ("reading/templates/report.md", "本周阅读 {{ total }} 分钟\n",
         "本周阅读 {{ total }} 分钟，日均 {{ average }} 分钟。\n\n| 时段 | 总时长 |\n| --- | ---: |\n| 工作日 | {{ weekdays }} |\n| 周末 | {{ weekend }} |\n"),
        ("reading/tests/test_weekly.py", nil,
         "def test_average():\n    assert report([25,40,55,20,30,65,45]).average == 40\n\ndef test_zero_day():\n    assert report([0,0,0,0,0,0,70]).average == 10\n\ndef test_weekend():\n    assert report([25,40,55,20,30,65,45]).weekend == 110\n"),
        ("reading/charts.py", "peak = 60\n", "peak = max(minutes)\nlabels = list('一二三四五六日')\n"),
        ("reading/templates/cover.md", nil, "# 一周阅读手记\n\n{{ cover }}\n"),
        ("reading/export.py", "write(report, path)\n", "write(report, path, encoding='utf-8')\n"),
        ("reading/README.md", nil, "## 生成周报\n\n按周一至周日的顺序准备七条记录。\n未阅读的日期填 0。\n\n运行 python -m reading.weekly week.csv\n")
    ]
    static let result: ProjectEditResults = {
        let operation = UUID()
        let files = contents.enumerated().map { i, sample -> ProjectEditFile in
            let diff = ProjectLineDiff(before: sample.1, after: sample.2)
            return .init(id: UUID(), operation: operation, order: i + 1, kind: sample.1 == nil ? .create : .modify,
                         name: sample.0, destination: nil, status: .verified, reason: nil, added: diff.added,
                         removed: diff.removed, undone: false, canUndo: true, canRedo: false,
                         expires: .now.addingTimeInterval(86400), action: .apply)
        }
        return .init(run: run, chat: chat, area: area, project: project, target: host, binding: binding,
                     revision: 9, files: files, reviews: [])
    }()

    static let paused: ProjectEditResults = {
        let file = ProjectEditFile(id: UUID(), operation: UUID(), order: 0, kind: .modify,
            name: contents[0].0, destination: nil, status: .pending, reason: "review",
            added: nil, removed: nil, undone: false, canUndo: false, canRedo: false,
            expires: .now.addingTimeInterval(1200), action: .apply)
        let review = ProjectEditReview(id: file.operation, fingerprint: String(repeating: "a", count: 64),
            sequence: 1, expires: .now.addingTimeInterval(1200), selected: [file.id], action: .apply)
        return .init(run: UUID(), chat: chat, area: area, project: project, target: host, binding: binding,
                     revision: 1, files: [file], reviews: [review])
    }()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.host == "127.0.0.1",
              request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic",
              request.value(forHTTPHeaderField: ProjectEditProtocol.header) == ProjectEditProtocol.version
        else { client?.urlProtocol(self, didFailWithError: ServerError.invalidAddress); return }
        let result = url.path.contains(Self.paused.run.uuidString) ? Self.paused : Self.result
        let prefix = "/api/v1/tasks/\(result.run)/edit-results"
        guard url.path.hasPrefix(prefix) else { return } // Never let poll requests leave the fixture.
        guard request.httpMethod == "GET" else {
            Issue.record("Opening changes submitted a mutation")
            client?.urlProtocol(self, didFailWithError: ServerError.invalidResponse)
            return
        }
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let body: Data
            if url.path == prefix {
                body = try encoder.encode(result)
            } else if let i = result.files.firstIndex(where: { url.path == prefix + "/\(result.revision)/\($0.id)/0" }) {
                let pair = Self.contents[i]
                body = try encoder.encode(ProjectLineDiff.page(before: pair.1, after: pair.2,
                    file: result.files[i].id, revision: result.revision, offset: 0))
            } else { throw ServerError.invalidResponse }
            let header = [ProjectEditProtocol.header: ProjectEditProtocol.version]
            guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: header)
            else { throw ServerError.invalidResponse }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
}

@MainActor
struct ChatProjectEditSummaryTests {
    private typealias Peer = EditReadingTransport

    @Test(.timeLimit(.minutes(1))) func authorizedReplyAndActivityShareOneReadOnlyProjection() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Peer.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([], session: { .interactive }, permits: { _, _ in false }) }
        defer { workspace.stopTestPeer() }
        var state = AppState()
        state.areas = [Area(id: Peer.area, name: "Reading", icon: .book, sortOrder: 0)]
        state.projects = [Project(name: "Reading log", areaID: Peer.area, id: Peer.project)]
        var chat = Chat(title: "Reading", role: .task, projectID: Peer.project, areaID: Peer.area, id: Peer.chat)
        let input = Message("Update the weekly report.", role: .user)
        var output = Message("Weekly report", role: .assistant, id: Peer.run)
        let turn = ChatTurnIdentity(workspaceID: Peer.workspace, areaID: Peer.area, projectID: Peer.project,
            chatID: Peer.chat, originMessageID: input.id, taskID: Peer.run, attemptID: UUID())
        output.turnIdentity = turn
        chat.messages = [input, output]
        state.chats = [chat]
        var run = RunSummary(title: "Weekly report", chatID: Peer.chat, id: Peer.run, inputMessageID: input.id)
        run.status = .completed
        run.projectEditReview = false
        run.hasOperations = true
        state.tasks = [run]
        let cursor = SyncCursor(workspaceID: Peer.workspace, generation: UUID(), position: 0)
        let progress = TaskProgress(workspaceID: Peer.workspace, taskID: Peer.run, chatID: Peer.chat,
            originMessageID: input.id, attemptID: turn.attemptID, sequence: 3, status: .completed,
            phase: .completed, verified: 0, missing: 0, date: .now)
        try ServerClient.$testSession.withValue(session) {
            let client = try ServerClient(endpoint: ServerEndpoint("https://127.0.0.1:41972"),
                                          credential: .init(token: "synthetic", deviceID: Peer.host))
            try workspace.activateLoopbackPeer(.init(state: state, cursor: cursor, progress: [progress]),
                                               using: client, local: true)
        }
        let projection = try await workspace.authenticated().editResults(Peer.run)
        #expect(EditReading(projection.files).totals == .init(added: 29, removed: 4))
        let scope = try #require(EditReadScope(workspace, run: Peer.run, turn: turn))
        #expect(scope.matches(projection))
        #expect(editResultsCurrent(workspace, projection))
        if let path = ProcessInfo.processInfo.environment["AIDES_EDIT_SUMMARY_WINDOWS"] {
            for narrow in [false, true] {
                try await capture(workspace, chat: chat, path: path, narrow: narrow)
            }
        }
        workspace.state.chats[0].archivedAt = .now
        #expect(!editResultsCurrent(workspace, projection))
        #expect(EditReadScope(workspace, run: Peer.run, turn: turn)?.archived == true)
        workspace.state.chats[0].messages[1] = output.displaying("private", until: .now.addingTimeInterval(60))
        #expect(EditReadScope(workspace, run: Peer.run, turn: turn) == nil)
        #expect(EditReadScope(workspace, run: Peer.run) == nil)
        workspace.state.chats[0] = chat
        workspace.state.tasks[0].projectEditReview = nil
        #expect(EditReadScope(workspace, run: Peer.run, turn: turn) == nil)
        workspace.isConnected = false
        #expect(!editResultsCurrent(workspace, projection))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_EDIT_SUMMARY_WINDOWS"] != nil))
    func reviewAppearsAtOriginalQuestionBeforeThereIsAnAnswer() async throws {
        let directory = try #require(ProcessInfo.processInfo.environment["AIDES_EDIT_SUMMARY_WINDOWS"])
        let folder = URL(fileURLWithPath: directory, isDirectory: true)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Peer.self]
        let session = URLSession(configuration: config)
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([], session: { .interactive }, permits: { _, _ in false }) }
        defer {
            workspace.stopTestPeer()
            session.invalidateAndCancel()
        }
        let record = Peer.paused
        let input = Message("Update the weekly report.", role: .user)
        var chat = Chat(title: "Reading", role: .task, projectID: Peer.project, areaID: Peer.area, id: Peer.chat)
        chat.messages = [input]
        var state = AppState()
        state.areas = [Area(id: Peer.area, name: "Reading", icon: .book, sortOrder: 0)]
        state.projects = [Project(name: "Reading log", areaID: Peer.area, id: Peer.project)]
        state.chats = [chat]
        var task = RunSummary(title: "Weekly report", chatID: Peer.chat, id: record.run, inputMessageID: input.id)
        task.status = .waiting
        task.hasOperations = true
        task.projectEditReview = true
        state.tasks = [task]
        let cursor = SyncCursor(workspaceID: Peer.workspace, generation: UUID(), position: 0)
        try ServerClient.$testSession.withValue(session) {
            let client = try ServerClient(endpoint: ServerEndpoint("https://127.0.0.1:41972"),
                                          credential: .init(token: "synthetic", deviceID: UUID()))
            try workspace.activateLoopbackPeer(.init(state: state, cursor: cursor, progress: []), using: client, local: false)
        }
        workspace.files.board.host = Peer.host
        workspace.files.board.profiles = [.init(Peer.host, alias: "Studio", enabled: false)]
        let feed = AreaRunFeed(workspace: workspace, area: Peer.area, project: Peer.project)
        #expect(feed.rows.map(\.id) == [task.id] && feed.pending == 1)
        let timeline = ChatTimelineFixture(workspace: workspace, chat: chat, width: 780, height: 840)
        defer { timeline.window.close() }
        try await timeline.waitForElement { $0.accessibilityIdentifier?() == "edit-review-\(record.reviews[0].id)" }
        try await timeline.press("edit-file-\(record.files[0].id)")
        try await timeline.waitForElement { $0.accessibilityIdentifier?() == "edit-wide" }
        try timeline.capture(to: folder.appending(path: "paused-peer.png"))
        #expect(workspace.state.chats[0].messages == [input])
    }

    private func capture(_ workspace: Workspace, chat: Chat, path: String, narrow: Bool) async throws {
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try await ReadingBaselineWindowTests.withLanguage(narrow ? .english : .simplifiedChinese) {
            let width: CGFloat = narrow ? 452 : 864
            let label = narrow ? "en-452-dark" : "zh-864-light"
            let type = DesktopTypography(ui: narrow ? 16 : 13, code: narrow ? 15 : 13, content: narrow ? 20 : 16)
            let view = ChatTimelineFixture(workspace: workspace, chat: chat, width: width, height: 912, dark: narrow, type: type)
            defer { view.window.close() }
            try await view.waitForElement { $0.accessibilityIdentifier?() == "edit-more" }
            try view.capture(to: folder.appending(path: "\(label)-three.png"))
            let scroll = try #require(view.find(NSScrollView.self).max {
                ($0.documentView?.bounds.height ?? 0) < ($1.documentView?.bounds.height ?? 0)
            })
            let initial = scroll.contentView.bounds.minY
            try await view.press("edit-more")
            try await view.waitForElement { $0.accessibilityIdentifier?() == "edit-file-\(Peer.result.files[6].id)" }
            try view.capture(to: folder.appending(path: "\(label)-seven.png"))
            try await view.press("edit-file-\(Peer.result.files[0].id)")
            try await view.waitForElement { $0.accessibilityIdentifier?() == "edit-wide" }
            try view.capture(to: folder.appending(path: "\(label)-diff.png"))
            try await view.press("edit-wide")
            try await view.settle { view.window.attachedSheet != nil }
            try await ChatProjectEditActionTests().pressSheet(view, id: "edit-wide-close",
                capture: folder.appending(path: "\(label)-wide.png"))
            try await view.settle { view.window.attachedSheet == nil }
            try await view.waitForElement { $0.accessibilityIdentifier?() == "edit-wide" }
            // SwiftUI may snap a near-top initial offset to the edge as
            // the first items open. The subsequent full expansion must
            // preserve the actual position after returning from the sheet.
            let afterSheet = scroll.contentView.bounds.minY
            #expect(abs(afterSheet - initial) <= 2)
            try await view.press("edit-view-all")
            try await view.settle()
            try await Task.sleep(for: .milliseconds(280))
            try view.capture(to: folder.appending(path: "\(label)-all.png"))
            #expect(abs(scroll.contentView.bounds.minY - afterSheet) < 2)
            try await view.press("edit-view-all")
            try await view.settle()
        }
    }
}
#endif
