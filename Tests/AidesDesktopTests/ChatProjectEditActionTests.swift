#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

private struct EditActionFixture {
    let run = UUID(), area = UUID(), chat = UUID(), target = UUID(), binding = UUID(), project = UUID()
    let operation = UUID()
    let deadline = Date(timeIntervalSince1970: Date.now.timeIntervalSince1970.rounded(.up) + 120)

    func item(_ status: ProjectEditStatus = .verified, reason: String? = nil,
              undone: Bool = false, action: ProjectEditDirection = .apply) -> ProjectEditFile {
        let eligible = reason == nil && status == .verified
        return .init(id: UUID(), operation: operation, order: 1, kind: .modify, name: "folder/resume.txt",
                     destination: nil, status: status, reason: reason, added: nil, removed: nil, undone: undone,
                     canUndo: eligible && !undone, canRedo: eligible && undone, expires: deadline, action: action)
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

@MainActor struct ChatProjectEditActionTests {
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

@MainActor private final class EditActionPeer {
    var snapshot: ProjectEditResults
    let updated: ProjectEditResults
    var reads = 0
    var posts: [EditSubmission] = []
    var loseResponse = false

    init(initial: ProjectEditResults, updated: ProjectEditResults) {
        snapshot = initial
        self.updated = updated
    }
}

private final class EditActionTransport: URLProtocol, @unchecked Sendable {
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
        let result: ProjectEditResults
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
        }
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
