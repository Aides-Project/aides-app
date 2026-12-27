#if DEBUG
import AidesCore
import AppKit
import Foundation
import Testing
@testable import AidesDesktop

struct EditActionFixture {
    let run = UUID(), area = UUID(), chat = UUID(), target = UUID(), binding = UUID(), project = UUID()
    let operation = UUID()
    let deadline = Date(timeIntervalSince1970: Date.now.timeIntervalSince1970.rounded(.up) + 120)

    func item(_ status: ProjectEditStatus = .verified, reason: String? = nil,
              undone: Bool = false, action: ProjectEditDirection = .apply,
              path: String = "folder/resume.txt", id: UUID = UUID()) -> ProjectEditFile {
        let eligible = reason == nil && status == .verified
        return .init(id: id, operation: operation, order: 1, kind: .modify, name: path,
                     destination: nil, status: status, reason: reason, added: status == .verified ? 1 : nil,
                     removed: status == .verified ? 1 : nil, undone: undone,
                     canUndo: eligible && !undone, canRedo: eligible && undone, expires: deadline, action: action)
    }

    @MainActor func open(_ workspace: Workspace, transport: URLSession) throws -> Chat {
        let cursor = SyncCursor(workspaceID: UUID(), generation: UUID(), position: 0)
        var state = AppState()
        state.areas = [Area(id: area, name: "Reading", icon: .book, sortOrder: 0)]
        state.projects = [Project(name: "Reading log", areaID: area, id: project)]
        var thread = Chat(title: "Weekly digest", role: .task, projectID: project, areaID: area, id: chat)
        let input = Message("Update the weekly reading report.", role: .user)
        var reply = Message("Weekly report", role: .assistant, id: run)
        let turn = ChatTurnIdentity(workspaceID: cursor.workspaceID, areaID: area, projectID: project, chatID: chat,
                                    originMessageID: input.id, taskID: run, attemptID: UUID())
        reply.turnIdentity = turn
        thread.messages = [input, reply]
        state.chats = [thread]
        var task = RunSummary(title: "Reading report", chatID: chat, id: run, inputMessageID: input.id)
        task.status = .completed
        task.hasOperations = true
        task.projectEditReview = false
        state.tasks = [task]
        let progress = TaskProgress(workspaceID: cursor.workspaceID, taskID: run, chatID: chat,
            originMessageID: input.id, attemptID: turn.attemptID, sequence: 3, status: .completed,
            phase: .completed, verified: 0, missing: 0, date: .now)
        try ServerClient.$testSession.withValue(transport) {
            let client = try ServerClient(endpoint: ServerEndpoint("https://127.0.0.1:41968"),
                                          credential: .init(token: "synthetic", deviceID: target))
            try workspace.activateLoopbackPeer(.init(state: state, cursor: cursor, progress: [progress]),
                                               using: client, local: true)
        }
        workspace.files.board.profiles = [.init(target, alias: "Studio", enabled: false)]
        return thread
    }

    func result(_ files: [ProjectEditFile], revision: Int = 8) -> ProjectEditResults {
        let rows = files.filter { $0.status == .pending }
        let reviews: [ProjectEditReview] = rows.first.map {
            [.init(id: operation, fingerprint: String(repeating: "e", count: 64), sequence: 1, expires: deadline,
                   selected: rows.map(\.id), action: $0.action)]
        } ?? []
        return .init(run: run, chat: chat, area: area, project: project, target: target, binding: binding,
                     revision: revision, files: files, reviews: reviews)
    }
}

@Suite(.serialized)
@MainActor struct ChatProjectEditActionTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_EDIT_ACTION_WINDOWS"] != nil),
          .timeLimit(.minutes(1)))
    func twoReplyWindowsShareActualClicksAndDoNotTouchConflicts() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_EDIT_ACTION_WINDOWS"])
        let output = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let fixture = EditActionFixture()
        let originals = (0..<7).map { fixture.item(path: "reading/section-\($0).md") }
        let restored = originals.map { fixture.item(undone: true, path: $0.name, id: $0.id) }
        let peer = EditActionPeer(initial: fixture.result(originals),
            updated: fixture.result([restored[0]] + originals.dropFirst(), revision: 9))
        EditActionTransport.peer = peer
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [EditActionTransport.self]
        let transport = URLSession(configuration: config)
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([], session: { .interactive }, permits: { _, _ in false }) }
        defer {
            workspace.stopTestPeer()
            transport.invalidateAndCancel()
            EditActionTransport.peer = nil
        }
        let chat = try fixture.open(workspace, transport: transport)
        let primary = ChatTimelineFixture(workspace: workspace, chat: chat, width: 780, height: 870)
        let second = ChatTimelineFixture(workspace: workspace, chat: chat, width: 478, height: 860, dark: true)
        defer { primary.window.close(); second.window.close() }
        try await primary.waitForElement { $0.accessibilityIdentifier?() == "edit-undo" }
        try await second.waitForElement { $0.accessibilityIdentifier?() == "edit-undo" }
        let id = originals[0].id
        try await primary.press("edit-file-\(id)")
        try await primary.press("edit-undo-\(id)")
        try await second.waitForElement { $0.accessibilityIdentifier?() == "edit-redo" }
        try second.capture(to: output.appending(path: "mixed-dark.png"))
        try assertReverse(peer, count: 1, selected: [id], action: .undo)
        peer.updated = fixture.result(originals, revision: 10)
        try await second.press("edit-redo")
        try await primary.waitForElement { $0.accessibilityIdentifier?() == "edit-undo-\(id)" }
        try assertReverse(peer, count: 2, selected: [id], action: .redo)
        peer.updated = fixture.result(restored, revision: 11)
        try await primary.press("edit-undo")
        try await second.waitForElement { $0.accessibilityIdentifier?() == "edit-redo" }
        try assertReverse(peer, count: 3, selected: originals.map(\.id), action: .undo)
        try second.capture(to: output.appending(path: "undone-dark.png"))
        peer.updated = fixture.result(originals, revision: 12)
        try await second.press("edit-redo")
        try await primary.waitForElement { $0.accessibilityIdentifier?() == "edit-undo" }
        try assertReverse(peer, count: 4, selected: originals.map(\.id), action: .redo)

        // Simulate a user edit that changes eligibility without advancing
        // the run's revision. A stale click must only trigger a fresh read.
        let conflict = fixture.item(reason: "conflict", path: originals[0].name, id: id)
        peer.snapshot = fixture.result([conflict] + originals.dropFirst(), revision: 12)
        try await primary.press("edit-undo")
        try await second.waitForElement { $0.accessibilityIdentifier?() == "edit-issues" }
        #expect(peer.posts.count == 4)
        try await primary.press("edit-issues")
        try await primary.settle { primary.window.attachedSheet != nil }
        peer.updated = fixture.result([conflict] + restored.dropFirst(), revision: 13)
        try await pressSheet(primary, id: "edit-only-undo", capture: output.appending(path: "conflict.png"))
        try await second.settle { peer.posts.count == 5 }
        try assertReverse(peer, count: 5, selected: Array(originals.dropFirst().map(\.id)), action: .undo)

        let pending = [fixture.item(.pending, action: .redo, path: "reading/section-1.md"),
                       fixture.item(.pending, action: .redo, path: "reading/section-2.md")]
        peer.snapshot = fixture.result(pending, revision: 14)
        workspace.state.revision += 1
        try await primary.press("edit-review-\(fixture.operation)")
        try await primary.settle { primary.window.attachedSheet != nil }
        try await pressSheet(primary, id: "edit-approve-\(pending[1].id)")
        #expect(peer.posts.count == 5)
        // A revision invalidates the sheet and the selection, even before
        // the next projection arrives. The user must choose anew.
        workspace.state.revision += 1
        try await primary.settle { primary.window.attachedSheet == nil }
        try await primary.press("edit-review-\(fixture.operation)")
        try await primary.settle { primary.window.attachedSheet != nil }
        try await pressSheet(primary, id: "edit-approve-\(pending[1].id)")
        #expect(peer.posts.count == 5)
        let rejected = fixture.item(.denied, action: .redo, path: pending[0].name, id: pending[0].id)
        peer.updated = fixture.result([originals[2], rejected], revision: 15)
        try await pressSheet(primary, id: "edit-confirm-review", capture: output.appending(path: "review.png"))
        try await second.settle { peer.posts.count == 6 }
        guard case .decision(let bound) = peer.posts.last else { throw ServerError.invalidResponse }
        #expect(bound.selected == [pending[1].id])
        #expect(bound.revision == 14)
        try await second.waitForElement { $0.accessibilityIdentifier?() == "edit-undo" }
        try second.capture(to: output.appending(path: "partial-dark.png"))
    }

    private func assertReverse(_ peer: EditActionPeer, count: Int, selected: [UUID], action: ProjectEditDirection) throws {
        #expect(peer.posts.count == count)
        guard case .reverse(let request) = peer.posts.last else { throw ServerError.invalidResponse }
        #expect(request.action == action)
        #expect(request.selected == selected)
    }

    func pressSheet(_ host: ChatTimelineFixture, id: String, capture: URL? = nil) async throws {
        try await Task.sleep(for: .milliseconds(350))
        let sheet = try #require(host.window.attachedSheet)
        let view = try #require(sheet.contentView)
        view.layoutSubtreeIfNeeded()
        if let capture {
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let bytes = try #require(bitmap.representation(using: .png, properties: [:]))
            try bytes.write(to: capture)
        }
        try await host.settle {
            _ = view.accessibilityHitTest(sheet.convertPoint(toScreen: .init(x: 20, y: 20)))
            var queue: [AnyObject] = [view]
            var seen = Set<ObjectIdentifier>()
            while let item = queue.popLast(), seen.count < 1000 {
                guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
                if item.accessibilityIdentifier?() == id, item.accessibilityPerformPress?() == true { return true }
                queue += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
            }
            return false
        }
    }


    @Test func reverseOnlyVerifiedReferencesAndRespectRecoveryTime() throws {
        let fixture = EditActionFixture()
        let files = (0..<6).map { _ in fixture.item() }
        let conflict = fixture.item(reason: "conflict")
        let undone = fixture.item(undone: true)
        let result = fixture.result(files + [conflict, undone, fixture.item(.failed), fixture.item(.dispatched),
                                             fixture.item(.unknown), fixture.item(.unavailable)])
        let items = files.map(\.id)
        #expect(result.reversible(.undo) == files)
        #expect(result.reversible(.redo) == [undone])
        #expect(result.reversal(.undo, items: []) == nil)
        #expect(result.reversal(.apply, items: items) == nil)
        #expect(result.reversal(.redo, items: items) == nil)
        #expect(result.reversal(.undo, items: items + [conflict.id]) == nil)
        #expect(result.reversal(.undo, items: items + [items[0]]) == nil)
        let batch = try #require(result.reversal(.undo, items: items))
        let one = try #require(result.reversal(.undo, items: [items[2]]))
        #expect(batch != result.reversal(.undo, items: items))
        #expect(one.valid(for: result, now: .now))
        #expect(!one.valid(for: fixture.result(files, revision: 9), now: .now))
        #expect(!batch.valid(for: result, now: fixture.deadline))
        #expect(result.reversal(.redo, items: [undone.id]) != nil)
    }

    @Test func separateLaterChangesFromUnconfirmedWritesAndReversibleRows() {
        let fixture = EditActionFixture()
        let safe = (0..<6).map { _ in fixture.item() }
        let blocked = fixture.item(reason: "conflict")
        let restored = fixture.item(undone: true)
        let incomplete = [fixture.item(.failed), fixture.item(.unknown), fixture.item(.skipped)]
        let results = fixture.result(safe + [blocked, restored] + incomplete)
        let options = EditRecoveryOptions(results)
        #expect(options.mixed)
        #expect(options.undo == safe.map(\.id))
        #expect(options.redo == [restored.id])
        #expect(options.issues == incomplete)
        #expect(options.blocked == [blocked])
        let expired = EditRecoveryOptions(results, now: fixture.deadline)
        #expect(expired.undo.isEmpty && expired.redo.isEmpty)
    }

    @Test func reviewBindsExactOperationSelectionAndDirection() throws {
        let fixture = EditActionFixture()
        for action in [ProjectEditDirection.apply, .undo, .redo] {
            let first = fixture.item(.pending, action: action), second = fixture.item(.pending, action: action)
            let result = fixture.result([first, second])
            let review = try #require(result.reviews.first)
            let chosen = try #require(result.editDecision(review, selection: [second.id]))
            #expect(chosen == .decision(.init(revision: result.revision, id: review.id, fingerprint: review.fingerprint,
                                              sequence: 1, selected: [second.id])))
            #expect(result.editDecision(review, selection: []) != nil)
            #expect(result.editDecision(review, selection: [UUID()]) == nil)
            #expect(result.editDecision(review, selection: [], now: fixture.deadline) == nil)
            #expect(!chosen.valid(for: fixture.result([second], revision: 9), now: .now))
            #expect(!chosen.valid(for: fixture.result([first, fixture.item(.failed)]), now: .now))
        }
    }

    @Test func rapidClicksAcrossWindowsUseOneGatePerWorkspaceRun() {
        let gate = EditActionGate()
        let key = EditActionGate.Key(workspace: UUID(), run: UUID())
        #expect(gate.begin(key))
        #expect(!gate.begin(key))
        #expect(gate.begin(.init(workspace: UUID(), run: key.run)))
        #expect(gate.begin(.init(workspace: key.workspace, run: UUID())))
        gate.finish(key)
        #expect(!gate.busy(key))
    }

    @Test func recheckThenPostOnceThroughNegotiatedServerClient() async throws {
        let fixture = EditActionFixture()
        let file = fixture.item(), pending = fixture.item(.pending)
        let original = fixture.result([file])
        let proposal = fixture.result([pending])
        let reversal = try #require(original.reversal(.undo, items: [file.id]))
        let review = try #require(proposal.reviews.first)
        let decision = try #require(proposal.editDecision(review, selection: [pending.id]))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [EditActionTransport.self]
        let transport = URLSession(configuration: config)
        defer { transport.invalidateAndCancel(); EditActionTransport.peer = nil }
        let peer = EditActionPeer(initial: original, updated: fixture.result([file], revision: 9))
        EditActionTransport.peer = peer
        try await ServerClient.$testSession.withValue(transport) {
            let client = try ServerClient(endpoint: ServerEndpoint("https://127.0.0.1:41968"),
                                          credential: .init(token: "synthetic", deviceID: UUID()))
            try await client.submitEdit(reversal, observed: original) { true }
            peer.snapshot = proposal
            try await client.submitEdit(decision, observed: proposal) { true }
            #expect(peer.posts == [reversal, decision])
            peer.snapshot = fixture.result([fixture.item(reason: "conflict")])
            do {
                try await client.submitEdit(reversal, observed: original) { true }
                Issue.record("Stale external edit")
            } catch ServerError.response(409, _) {}
            peer.snapshot = original
            let reads = peer.reads
            do {
                try await client.submitEdit(reversal, observed: original) { peer.reads == reads }
                Issue.record("Session retired during the read")
            } catch is CancellationError {}
            #expect(peer.posts == [reversal, decision])
            peer.loseResponse = true
            do {
                try await client.submitEdit(reversal, observed: original) { true }
                Issue.record("Lost response reported as success")
            } catch {}
            #expect(peer.posts == [reversal, decision, reversal])
            #expect(peer.reads == 5)
        }
    }
}

@MainActor final class EditActionPeer {
    var snapshot: ProjectEditResults
    var updated: ProjectEditResults
    var reads = 0
    var posts: [EditSubmission] = []
    var loseResponse = false

    init(initial: ProjectEditResults, updated: ProjectEditResults) {
        snapshot = initial
        self.updated = updated
    }
}

final class EditActionTransport: URLProtocol, @unchecked Sendable {
    @MainActor static var peer: EditActionPeer?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    private struct Delivery: Sendable {
        let request: EditActionTransport
        @MainActor func run() {
            do { try request.deliver() }
            catch { request.client?.urlProtocol(request, didFailWithError: error) }
        }
    }

    override func startLoading() {
        let delivery = Delivery(request: self)
        Task { @MainActor in delivery.run() }
    }

    @MainActor private func deliver() throws {
        guard let peer = Self.peer, let url = request.url, url.host == "127.0.0.1",
              request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic",
              request.value(forHTTPHeaderField: ProjectEditProtocol.header) == ProjectEditProtocol.version
        else { throw ServerError.invalidAddress }
        let path = "/api/v1/tasks/\(peer.snapshot.run.uuidString)/edit-results"
        guard url.path.hasPrefix(path) else { return } // Keep unrelated loopback polling in this fixture.
        let result: ProjectEditResults
        if request.httpMethod == "GET", url.path != path {
            guard let row = peer.snapshot.files.first(where: { url.path.hasSuffix("/\($0.id)/0") })
            else { throw ServerError.invalidAddress }
            try respond(try ProjectLineDiff.page(before: "before", after: "after", file: row.id,
                                                  revision: peer.snapshot.revision, offset: 0), url: url)
            return
        }
        if request.httpMethod == "GET", url.path == path {
            peer.reads += 1
            result = peer.snapshot
        } else {
            guard request.httpMethod == "POST" else { throw ServerError.invalidAddress }
            let decoder = JSONDecoder()
            if url.path == path + "/reverse" {
                peer.posts.append(.reverse(try decoder.decode(ProjectEditReverseRequest.self, from: body())))
            } else if url.path == path + "/decision" {
                peer.posts.append(.decision(try decoder.decode(ProjectEditReviewRequest.self, from: body())))
            } else { throw ServerError.invalidAddress }
            if peer.loseResponse { throw URLError(.networkConnectionLost) }
            result = peer.updated
            peer.snapshot = result
        }
        try respond(result, url: url)
    }

    private func respond(_ result: some Encodable, url: URL) throws {
        let headers = [ProjectEditProtocol.header: ProjectEditProtocol.version]
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)
        else { throw ServerError.invalidResponse }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(result)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func body() throws -> Data {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { throw ServerError.invalidResponse }
        stream.open()
        defer { stream.close() }
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while bytes.count < 8192 {
            let count = stream.read(&buffer, maxLength: 1024)
            if count == 0 { return bytes }
            guard count > 0 else { throw ServerError.invalidResponse }
            bytes.append(contentsOf: buffer.prefix(count))
        }
        throw ServerError.invalidResponse
    }
}
#endif
