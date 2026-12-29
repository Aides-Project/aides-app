#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

/// The loopback identity provides a lease only. Its transport is invalidated
/// before connection. The four handlers below are the entire test service.
@MainActor
private final class ResearchPeer {
    let workspace = Workspace(preview: true)
    let owner = UUID(), chat = Chat(title: "Harbor", role: .task)
    let reader = HomeAgentReading()
    var draft: HomeResearchDraft { reader.research }
    var state = HomeAgentSnapshot(workspaceID: UUID(), revision: 1)
    var previews = [HomeResearchProposal]()
    var confirmations = [HomeResearchReview]()
    var reads = [HomeResearchReference]()
    var cancellations = [HomeResearchReference]()
    var delayedPreview: CheckedContinuation<Void, Never>?
    var delayedDetail: CheckedContinuation<Void, Never>?
    var delayedConfirm: CheckedContinuation<Void, Never>?
    var pausePreview = false, pauseDetail = false, pauseConfirm = false
    var tamperPreview = false, reject = false, lostResponse = false, lostBeforeReceipt = false
    var status = WorkStatus.running
    let task = UUID()
    let question = "Compare a 3 m tide and a 1 m tide."
    let model: ModelProfile

    init() throws {
        var app = AppState()
        let connection = CloudPreviewData.save(.chatGPTSubscription, to: &app)
        _ = app.enableCloudConnection(connection)
        model = try #require(app.chatModels.first)
        let requests = ConnectionRequests(revoked: {})
        requests.invalidate()
        let peer = ServerClient(endpoint: try ServerEndpoint("http://127.0.0.1:53127"),
                                credential: .init(token: "synthetic", deviceID: owner), requests: requests)
        workspace.previewPeer(peer, cursor: .init(workspaceID: state.workspaceID, generation: UUID(), position: 0))
        app.chats = [chat]
        app.chats[0].messages = [Message("Private prior chat text T9.", role: .user)]
        workspace.state = app
        var local = HomeAgentConversation()
        local.turns = [.init(question: "Local question N4", answer: "Local answer P2")]
        state.conversations = [local]
        state.research = []
        reader.select(local)
        reader.draft = "Private Home draft D7"
    }

    func start() async throws {
        let research = HomeResearchAPI(preview: { input in
            self.previews.append(input)
            let proposal = self.tamperPreview ? HomeResearchProposal(workspaceID: input.workspaceID,
                requestID: input.requestID, chatID: input.chatID, modelID: input.modelID,
                question: input.question + " plus some other material") : input
            let route = try #require(self.workspace.state.researchRoute(input.modelID))
            if self.pausePreview { await withCheckedContinuation { self.delayedPreview = $0 } }
            return HomeResearchReview(proposal: proposal, token: UUID(), chatTitle: self.chat.title, route: route,
                                      contextRevision: 13, preferenceRevision: self.workspace.state.settings.preferenceRevision)
        }, confirm: { review in
            self.confirmations.append(review)
            if self.reject { throw ServerError.response(status: 409, message: "Review again") }
            if self.lostBeforeReceipt { throw URLError(.networkConnectionLost) }
            let summary = self.record(review)
            if self.pauseConfirm { await withCheckedContinuation { self.delayedConfirm = $0 } }
            if self.lostResponse { throw URLError(.timedOut) }
            return summary
        }, detail: { reference in
            self.reads.append(reference)
            let summary = try #require(self.state.research?.first)
            if self.pauseDetail { await withCheckedContinuation { self.delayedDetail = $0 } }
            return HomeResearchDetail(summary: summary, question: self.question,
                                      answer: summary.status == .completed ? "Difference of 2 m." : nil)
        }, cancel: { reference in
            self.cancellations.append(reference)
            let original = try #require(self.confirmations.first)
            self.status = .cancelled
            return self.record(original)
        })
        workspace.home.connect(workspaceID: state.workspaceID, deviceID: owner, revision: state.revision,
            api: HomeAgentAPI(fetch: { self.state }, action: { _ in throw CancellationError() },
                              claim: { _ in throw CancellationError() }, research: research),
            notices: .disabled)
        try await waitFor { self.workspace.home.snapshot != nil }
        draft.show(in: workspace)
    }

    func advance() {
        var next = HomeAgentSnapshot(workspaceID: state.workspaceID, revision: state.revision + 1)
        next.conversations = state.conversations
        next.research = state.research
        state = next
    }

    func record(_ value: HomeResearchReview) -> HomeResearchSummary {
        let input = value.proposal
        let id = ChatSubmission.messageID(device: owner, chat: chat.id, request: input.requestID)
        let reference = HomeResearchReference(workspaceID: state.workspaceID, taskID: task,
                                              requestID: input.requestID)
        let summary = HomeResearchSummary(reference: reference, chatID: chat.id, chatTitle: chat.title,
                                         inputMessageID: id, route: value.route, contextRevision: value.contextRevision,
                                         status: status, dispatched: true, updatedAt: .now)
        workspace.state.chats[0].messages = [Message(input.question, role: .user, id: id)]
        var run = RunSummary(title: chat.title, chatID: chat.id, modelID: input.modelID, id: task,
                             inputMessageID: id)
        run.status = status
        workspace.state.tasks = [run]
        advance()
        state.research = [summary]
        return summary
    }

    func fill() {
        draft.question = question
        draft.chatID = chat.id
        draft.modelID = model.id
    }

    func prepare() async throws -> HomeResearchReview {
        fill()
        await draft.prepare(in: workspace)
        return try #require(draft.review)
    }

    func waitFor(_ test: () -> Bool) async throws {
        for _ in 0..<200 where !test() { try await Task.sleep(for: .milliseconds(5)) }
        try #require(test())
    }
}

@MainActor
struct HomeResearchClientTests {
    @Test(arguments: ["password: synthetic-only", "synthetic medical record", "虚构病历"])
    func protectedTextNeverEntersAResearchPreview(_ question: String) async throws {
        let peer = try ResearchPeer()
        defer { peer.workspace.home.disconnect() }
        try await peer.start()
        peer.fill()
        peer.draft.question = question
        await peer.draft.prepare(in: peer.workspace)
        #expect(peer.draft.failure != nil && peer.draft.review == nil && peer.draft.question == question)
        #expect(peer.previews.isEmpty && peer.confirmations.isEmpty)
    }

    @Test(arguments: [false, true])
    func questionRequiresSeparateReviewAndSurvivesReceiptRace(_ loseResponse: Bool) async throws {
        let peer = try ResearchPeer()
        let draft = peer.draft, workspace = peer.workspace
        defer { workspace.home.disconnect() }
        try await peer.start()
        #expect(draft.presented && draft.question.isEmpty && !draft.canPrepare(in: workspace))
        let first = try await peer.prepare()
        draft.edit()
        await draft.confirm(first, in: workspace)
        #expect(peer.confirmations.isEmpty && draft.question == peer.question)
        let review = try await peer.prepare()
        #expect(review.token != first.token && review.proposal.requestID != first.proposal.requestID)
        #expect(!draft.canConfirm(first, in: workspace))
        #expect(!draft.canConfirm(review, in: workspace, now: .now.addingTimeInterval(301)))
        let data = try AppJSON.encoder().encode(review)
        let wire = String(decoding: data, as: UTF8.self)
        #expect(wire.contains(peer.question))
        for privateText in ["Private prior chat text T9", "Local question N4", "Local answer P2", "Private Home draft D7"] {
            #expect(!wire.contains(privateText))
        }
        peer.pauseConfirm = true
        peer.lostResponse = loseResponse
        let firstSend = Task { await draft.confirm(review, in: workspace) }
        try await peer.waitFor { peer.delayedConfirm != nil }
        await draft.confirm(review, in: workspace)
        #expect(draft.busy && draft.pending == review.proposal.requestID)
        if !loseResponse {
            workspace.home.observe(peer.state.revision)
            try await peer.waitFor { workspace.home.snapshot == peer.state }
            draft.recover(in: workspace)
        }
        peer.delayedConfirm?.resume()
        await firstSend.value
        await draft.confirm(review, in: workspace)
        #expect(peer.confirmations == [review] && peer.reads.isEmpty)
        #expect(draft.question.isEmpty && draft.pending == nil && peer.reader.draft == "Private Home draft D7")
        let task = try #require(draft.selected(in: workspace))
        #expect(task.status == .running && task.original(in: workspace.state)?.message == task.inputMessageID)
        draft.close()
        peer.status = .completed
        _ = peer.record(review)
        try await peer.start()
        #expect(draft.page == .list && draft.report(in: workspace) == nil && peer.reads.isEmpty)
        draft.select(task.reference, in: workspace)
        await draft.loadDetail(in: workspace)
        #expect(draft.report(in: workspace)?.answer == "Difference of 2 m.")
        await draft.cancel(task.reference, in: workspace)
        #expect(peer.reads == [task.reference] && peer.cancellations.isEmpty && peer.confirmations == [review])
        workspace.state.chats[0].archivedAt = .now
        #expect(task.original(in: workspace.state) == nil)
    }

    @Test(arguments: ["preview", "edited", "credentials", "archive", "preferences", "reconnect", "oldHost"])
    func invalidatedPreviewCannotSend(_ change: String) async throws {
        let peer = try ResearchPeer()
        let draft = peer.draft, workspace = peer.workspace
        defer { workspace.home.disconnect() }
        try await peer.start()
        if change == "preview" {
            peer.tamperPreview = true
            peer.fill()
            await draft.prepare(in: workspace)
            #expect(draft.review == nil && draft.failure != nil && peer.confirmations.isEmpty)
            return
        }
        let review = try await peer.prepare()
        switch change {
        case "edited": draft.question += " Edited"
        case "credentials": workspace.state.cloudConnections?[0].credentialRevision = 99
        case "archive": workspace.state.chats[0].archivedAt = .now
        case "preferences": workspace.state.settings.preferenceRevision += 1
        case "reconnect": try await peer.start()
        default:
            peer.state.research = nil
            await workspace.home.refresh()
            #expect(workspace.home.researchLease == nil)
        }
        #expect(!draft.canConfirm(review, in: workspace))
        await draft.confirm(review, in: workspace)
        #expect(peer.confirmations.isEmpty && draft.question.hasPrefix(peer.question))
    }

    @Test(arguments: ["rejected", "unknown", "cancel"])
    func unknownOutcomeIsNotAnInvitationToResend(_ outcome: String) async throws {
        let peer = try ResearchPeer()
        let draft = peer.draft, workspace = peer.workspace
        defer { workspace.home.disconnect() }
        try await peer.start()
        let review = try await peer.prepare()
        peer.reject = outcome == "rejected"
        peer.lostBeforeReceipt = outcome == "unknown"
        await draft.confirm(review, in: workspace)
        if outcome == "cancel" {
            let job = try #require(draft.selected(in: workspace))
            await draft.cancel(job.reference, in: workspace)
            await draft.cancel(job.reference, in: workspace)
            #expect(peer.cancellations == [job.reference])
            #expect(draft.selected(in: workspace)?.status == .cancelled)
        } else {
            #expect(draft.question == peer.question && draft.review == nil)
            #expect(draft.canPrepare(in: workspace) == peer.reject)
            if peer.lostBeforeReceipt {
                draft.close()
                try await peer.start()
                await draft.check(in: workspace)
                await draft.prepare(in: workspace)
                await draft.confirm(review, in: workspace)
                #expect(peer.previews.count == 1 && draft.pending == review.proposal.requestID)
                draft.discardUnconfirmed()
                #expect(draft.pending == nil && draft.question.isEmpty && !draft.canPrepare(in: workspace))
            }
        }
        #expect(peer.confirmations == [review])
    }

    @Test(arguments: [false, true])
    func disconnectOrRevocationWhileReadingDoesNotDisplayALateReport(_ revoke: Bool) async throws {
        let peer = try ResearchPeer()
        let draft = peer.draft, workspace = peer.workspace
        defer { workspace.home.disconnect() }
        try await peer.start()
        peer.status = .completed
        let review = try await peer.prepare()
        await draft.confirm(review, in: workspace)
        peer.pauseDetail = true
        let request = Task { await draft.loadDetail(in: workspace) }
        try await peer.waitFor { peer.delayedDetail != nil }
        if revoke {
            peer.state.research = []
            peer.advance()
            workspace.home.observe(peer.state.revision)
            #expect(draft.report(in: workspace) == nil)
            try await peer.waitFor { workspace.home.snapshot == peer.state }
        } else {
            workspace.home.disconnect()
        }
        peer.delayedDetail?.resume()
        await request.value
        #expect(draft.report(in: workspace) == nil && draft.selected(in: workspace) == nil)
    }

    @Test(arguments: [false, true])
    func aLateReviewCannotCrossAConnectionOrAnEdit(_ reconnect: Bool) async throws {
        let peer = try ResearchPeer()
        let draft = peer.draft, workspace = peer.workspace
        defer { workspace.home.disconnect() }
        try await peer.start()
        peer.pausePreview = true
        peer.fill()
        let request = Task { await draft.prepare(in: workspace) }
        try await peer.waitFor { peer.delayedPreview != nil }
        if reconnect {
            try await peer.start()
        } else {
            draft.question += " New terms."
        }
        peer.delayedPreview?.resume()
        await request.value
        #expect(draft.review == nil && draft.question.hasPrefix(peer.question) && peer.confirmations.isEmpty)
    }

    @Test func identicalChatAndRequestFromAnotherDeviceCannotReleaseAnUnconfirmedDraft() async throws {
        let peer = try ResearchPeer()
        let draft = peer.draft, workspace = peer.workspace
        defer { workspace.home.disconnect() }
        try await peer.start()
        peer.lostBeforeReceipt = true
        let review = try await peer.prepare()
        await draft.confirm(review, in: workspace)
        let request = review.proposal.requestID
        let other = ChatSubmission.messageID(device: UUID(), chat: peer.chat.id, request: request)
        let reference = HomeResearchReference(workspaceID: peer.state.workspaceID, taskID: UUID(), requestID: request)
        peer.state.research = [.init(reference: reference, chatID: peer.chat.id, chatTitle: peer.chat.title,
                                    inputMessageID: other, route: review.route, contextRevision: review.contextRevision,
                                    status: .running, dispatched: true, updatedAt: .now)]
        peer.advance()
        await draft.check(in: workspace)
        draft.select(reference, in: workspace)
        await draft.loadDetail(in: workspace)
        #expect(draft.pending == request && draft.question == peer.question)
        #expect(draft.summaries(in: workspace).isEmpty && peer.reads.isEmpty)
    }

    @Test func sourceIsRecheckedEvenBeforeTheRevocationNoticeArrives() async throws {
        let peer = try ResearchPeer()
        let draft = peer.draft, workspace = peer.workspace
        defer { workspace.home.disconnect() }
        try await peer.start()
        peer.status = .completed
        let review = try await peer.prepare()
        await draft.confirm(review, in: workspace)
        await draft.loadDetail(in: workspace)
        let summary = try #require(draft.selected(in: workspace))
        let original = await draft.original(summary.reference, in: workspace)
        #expect(original?.chat == peer.chat.id && original?.message == summary.inputMessageID)
        peer.state.research = []
        peer.advance()
        let unavailable = await draft.original(summary.reference, in: workspace)
        #expect(unavailable == nil && draft.report(in: workspace) == nil)
        #expect(peer.reads == [summary.reference] && peer.confirmations == [review])
    }
}
#endif
