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
    var state: HomeAgentSnapshot
    var previews = [HomeResearchProposal]()
    var confirmations = [HomeResearchReview]()
    var reads = [HomeResearchReference]()
    var cancellations = [HomeResearchReference]()
    var delayedPreview: CheckedContinuation<Void, Never>?
    var delayedDetail: CheckedContinuation<Void, Never>?
    var delayedConfirm: CheckedContinuation<Void, Never>?
    var delayedSearch: CheckedContinuation<Void, Never>?
    var pauseSearch = false
    var searches = [HomeResearchSourceRequest]()
    var materials = [HomeResearchMaterial]()
    var response: [HomeResearchMaterial]?
    var reportSources: [HomeResearchMaterial]?
    var comparisonInputs = [HomeResearchProposal]()
    var comparisonReceipts = [HomeResearchReview]()
    var subagentInputs = [HomeResearchProposal]()
    var subagentReceipts = [HomeResearchReview]()
    var alterConsent = false, stripReceipt = false
    var replacementDelivery: ComparisonDelivery?
    var delegationConflict = false
    var previewIssue: ServerError?
    var confirmationIssue: ServerError?
    var pausePreview = false, pauseDetail = false, pauseConfirm = false
    var tamperPreview = false, reject = false, lostResponse = false, lostBeforeReceipt = false
    var status = WorkStatus.running
    var reportedRequests = 2
    let task = UUID()
    let question = "Compare a 3 m tide and a 1 m tide."
    let model: ModelProfile

    init(workspaceID: UUID = UUID()) throws {
        state = HomeAgentSnapshot(workspaceID: workspaceID, revision: 1)
        var app = AppState()
        app.inputPolicyVersion = AppState.currentInputPolicy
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
        local.turns = [
            .init(question: "Local question N4", answer: "Local answer P2"),
            .init(question: "Private Home note D7", answer: "Legacy workspace only.")
        ]
        state.conversations = [local]
        state.research = []
        reader.select(local)
    }

    var selectedRecord: String? {
        reader.conversation(in: state)?.turns.last?.question
    }

    func enableComparison(first: String = "Café pier: tide 3 m", localOnly: Bool = false) {
        state.researchComparison = true
        for (index, text) in [first, "Port tide 1 m", "Outer buoy tide 5 m"].enumerated() {
            var origin = Chat(title: "Survey \(index)", role: .task)
            let message = Message(text, role: .user)
            origin.messages = [message, Message("Received.", role: .assistant)]
            workspace.state.chats.append(origin)
            var source = WorkspaceSource(workspace: state.workspaceID, area: nil, chat: origin.id,
                                         kind: .message, id: message.id, version: index + 1,
                                         position: MessageRole.user.rawValue, fingerprint: "synthetic",
                                         localOnly: index == 0 && localOnly)
            source.signature = "test-\(index)"
            materials.append(.init(source: source, title: origin.title, text: text))
        }
    }

    func choosePair() async throws {
        fill()
        draft.setComparing(true, in: workspace)
        draft.query = " tide "
        await draft.search(in: workspace)
        try #require(draft.candidates(in: workspace) == materials)
        for material in materials.prefix(2) { draft.toggle(material, in: workspace) }
        try #require(draft.canPrepare(in: workspace))
    }

    func allowChecks() throws {
        draft.setSubagents(true, in: workspace)
        try #require(!draft.canPrepare(in: workspace))
        var scope = try #require(draft.comparisonDraft)
        scope.shareAll()
        draft.updateComparisonDraft(scope, id: draft.sharingID, in: workspace)
        try #require(draft.canPrepare(in: workspace))
    }

    func start() async throws {
        var research = HomeResearchAPI(preview: { input in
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
            return HomeResearchDetail(summary: summary, question: self.subagentReceipts.first?.proposal.question ?? self.question,
                                      answer: summary.status == .completed ? "Difference of 2 m." : nil,
                                      materials: self.reportSources)
        }, cancel: { reference in
            self.cancellations.append(reference)
            let original = try #require(self.confirmations.first ?? self.subagentReceipts.first)
            self.status = .cancelled
            return self.record(original)
        })
        research.search = { query in
            self.searches.append(query)
            let result = self.materials
            if self.pauseSearch { await withCheckedContinuation { self.delayedSearch = $0 } }
            return result
        }
        research.comparePreview = { input in
            self.comparisonInputs.append(input)
            if let issue = self.previewIssue { throw issue }
            let route = try #require(self.workspace.state.researchRoute(input.modelID))
            if self.pausePreview { await withCheckedContinuation { self.delayedPreview = $0 } }
            let materials = input.sources?.compactMap { source in self.materials.first { $0.source == source } }
            return HomeResearchReview(proposal: input, token: UUID(), chatTitle: self.chat.title, route: route,
                                      contextRevision: 13, preferenceRevision: self.workspace.state.settings.preferenceRevision,
                                      materials: self.response ?? materials)
        }
        research.compareConfirm = { review in
            self.comparisonReceipts.append(review)
            if let issue = self.confirmationIssue { throw issue }
            self.reportSources = review.materials
            let summary = self.record(review)
            if self.lostResponse { throw URLError(.networkConnectionLost) }
            return summary
        }
        research.subagentPreview = { input in
            self.subagentInputs.append(input)
            if self.pausePreview { await withCheckedContinuation { self.delayedPreview = $0 } }
            if let issue = self.previewIssue { throw issue }
            if self.delegationConflict {
                throw ServerError.response(status: 422, message: "Check whether the question allows subtasks before comparing these messages.")
            }
            let route = try #require(self.workspace.state.researchRoute(input.modelID))
            let proposal = HomeResearchProposal(workspaceID: input.workspaceID,
                requestID: input.requestID, chatID: input.chatID, modelID: input.modelID,
                question: input.question, sources: input.sources,
                subagents: self.alterConsent ? .init(version: 2, maximumChildren: 2, additionalRequests: 4) : input.subagents,
                delivery: self.replacementDelivery ?? input.delivery)
            return HomeResearchReview(proposal: proposal, token: UUID(), chatTitle: self.chat.title, route: route,
                                      contextRevision: 13, preferenceRevision: self.workspace.state.settings.preferenceRevision,
                                      materials: Array(self.materials.prefix(2)))
        }
        research.subagentConfirm = { review in
            self.subagentReceipts.append(review)
            if let issue = self.confirmationIssue { throw issue }
            if self.reject { throw ServerError.response(status: 404, message: "Unsupported") }
            self.reportSources = review.materials
            let summary = self.record(review)
            if self.lostResponse { throw URLError(.networkConnectionLost) }
            return summary
        }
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
        next.researchComparison = state.researchComparison
        next.researchSubagentVersion = state.researchSubagentVersion
        next.researchSeparateChecks = state.researchSeparateChecks
        state = next
    }

    func record(_ value: HomeResearchReview) -> HomeResearchSummary {
        let input = value.proposal
        let id = ChatSubmission.messageID(device: owner, chat: chat.id, request: input.requestID)
        let reference = HomeResearchReference(workspaceID: state.workspaceID, taskID: task,
                                              requestID: input.requestID)
        let consent = stripReceipt ? nil : input.subagents
        let summary = HomeResearchSummary(reference: reference, chatID: chat.id, chatTitle: chat.title,
                                         inputMessageID: id, route: value.route, contextRevision: value.contextRevision,
                                         status: status, dispatched: true, updatedAt: .now,
                                         subagents: consent, requestsSent: consent == nil ? nil : reportedRequests)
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
    @Test(arguments: ["question", "comparison", "checks"], [0, 1, AppState.currentInputPolicy + 1])
    func unsupportedInputKeepsTheDraftWithoutPreviewOrConfirmation(_ mode: String, _ version: Int) async throws {
        let peer = try ResearchPeer()
        let draft = peer.draft, workspace = peer.workspace
        defer { workspace.home.disconnect() }
        if mode != "question" { peer.enableComparison() }
        if mode == "checks" { peer.state.researchSubagentVersion = ComparisonDelivery.reviewVersion }
        try await peer.start()
        if mode == "question" { peer.fill() }
        else {
            try await peer.choosePair()
            if mode == "checks" { try peer.allowChecks() }
        }
        let selected = draft.selection(in: workspace)
        let other = version == 0 ? nil : version
        workspace.state.inputPolicyVersion = other
        #expect(!draft.canPrepare(in: workspace))
        await draft.prepare(in: workspace)
        #expect(peer.previews.isEmpty && peer.comparisonInputs.isEmpty && peer.subagentInputs.isEmpty)
        workspace.state.inputPolicyVersion = AppState.currentInputPolicy
        await draft.prepare(in: workspace)
        let review = try #require(draft.review)
        #expect(review.proposal.inputPolicyVersion == AppState.currentInputPolicy)
        workspace.state.inputPolicyVersion = other
        #expect(!draft.canConfirm(review, in: workspace))
        await draft.confirm(review, in: workspace)
        draft.recover(in: workspace)
        #expect(draft.review == nil && draft.question == peer.question && draft.pending == nil)
        #expect(draft.selection(in: workspace) == selected && peer.selectedRecord == "Private Home note D7")
        workspace.state.inputPolicyVersion = AppState.currentInputPolicy
        await draft.confirm(review, in: workspace)
        #expect(peer.confirmations.isEmpty && peer.comparisonReceipts.isEmpty && peer.subagentReceipts.isEmpty)
        #expect(draft.canPrepare(in: workspace))
    }

    @Test func losingInputSupportCannotHideAReceiptOrBlockCancellation() async throws {
        let peer = try ResearchPeer()
        let draft = peer.draft, workspace = peer.workspace
        defer { workspace.home.disconnect() }
        try await peer.start()
        let review = try await peer.prepare()
        await draft.confirm(review, in: workspace)
        workspace.state.inputPolicyVersion = nil
        await draft.check(in: workspace)
        let job = try #require(draft.selected(in: workspace))
        await draft.loadDetail(in: workspace)
        #expect(draft.report(in: workspace)?.summary == job)
        await draft.cancel(job.reference, in: workspace)
        #expect(draft.selected(in: workspace)?.status == .cancelled)
        #expect(peer.confirmations == [review] && peer.cancellations == [job.reference])
    }

    @Test func latePreviewCannotReopenAfterPolicyWithdrawal() async throws {
        let peer = try ResearchPeer()
        let draft = peer.draft, workspace = peer.workspace
        defer { workspace.home.disconnect() }
        try await peer.start()
        peer.fill()
        peer.pausePreview = true
        let pending = Task { await draft.prepare(in: workspace) }
        try await peer.waitFor { peer.delayedPreview != nil }
        workspace.state.inputPolicyVersion = nil
        draft.recover(in: workspace)
        workspace.state.inputPolicyVersion = AppState.currentInputPolicy
        peer.delayedPreview?.resume()
        await pending.value
        #expect(draft.review == nil && draft.question == peer.question && draft.canPrepare(in: workspace))
        #expect(peer.previews.count == 1 && peer.confirmations.isEmpty)
    }

    @Test(arguments: ["password: synthetic-only", "passport number: AA1234567", "护照号：AB1234567"])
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

    @Test(arguments: ["synthetic medical record", "虚构病历", "诊断 Xcode 启动失败，核对检查报告", "诊断：构建失败"])
    func freeTextKeepsTheChosenRouteAndRequiresASeparateConfirmation(_ text: String) async throws {
        let peer = try ResearchPeer()
        let draft = peer.draft, workspace = peer.workspace
        defer { workspace.home.disconnect() }
        peer.enableComparison(first: text)
        try await peer.start()
        peer.fill()
        draft.question = text
        await draft.prepare(in: workspace)
        let first = try #require(draft.review)
        #expect(first.proposal.question.utf8.elementsEqual(text.utf8))
        #expect(first.proposal.inputPolicyVersion == AppState.currentInputPolicy)
        #expect(first.materials == nil && peer.previews == [first.proposal] && peer.confirmations.isEmpty)
        draft.edit()
        draft.setComparing(true, in: workspace)
        draft.query = text
        await draft.search(in: workspace)
        #expect(peer.searches.map(\.query) == [text])
        try #require(draft.candidates(in: workspace) == peer.materials)
        let selected = Array(peer.materials.prefix(2))
        for material in selected { draft.toggle(material, in: workspace) }
        await draft.prepare(in: workspace)
        let comparison = try #require(draft.review)
        #expect(comparison.proposal.question.utf8.elementsEqual(text.utf8))
        #expect(comparison.materials == selected && comparison.proposal.sources == selected.map(\.source))
        #expect(comparison.route == first.route && peer.comparisonInputs == [comparison.proposal])
        await draft.confirm(first, in: workspace)
        #expect(peer.confirmations.isEmpty && peer.comparisonReceipts.isEmpty)
        await draft.confirm(comparison, in: workspace)
        #expect(peer.comparisonReceipts == [comparison] && peer.subagentReceipts.isEmpty)
        #expect(draft.selected(in: workspace)?.reference.requestID == comparison.proposal.requestID)
    }

    @Test(arguments: ["password: synthetic-only", "passport number: AA1234567", "诊断时发现验证码 456789"])
    func protectedSearchTermsAndReturnedOriginalsStayOutOfReviews(_ text: String) async throws {
        let peer = try ResearchPeer()
        let draft = peer.draft, workspace = peer.workspace
        defer { workspace.home.disconnect() }
        peer.enableComparison(first: text)
        try await peer.start()
        peer.fill()
        draft.setComparing(true, in: workspace)
        draft.query = text
        await draft.search(in: workspace)
        #expect(peer.searches.isEmpty && draft.failure != nil)
        draft.query = "tide"
        await draft.search(in: workspace)
        #expect(peer.searches.map(\.query) == ["tide"])
        #expect(draft.candidates(in: workspace).isEmpty && draft.failure != nil)
        for material in peer.materials.prefix(2) { draft.toggle(material, in: workspace) }
        await draft.prepare(in: workspace)
        #expect(!draft.canPrepare(in: workspace) && draft.review == nil && draft.selection(in: workspace).isEmpty)
        #expect(peer.previews.isEmpty && peer.comparisonInputs.isEmpty && peer.subagentInputs.isEmpty)
    }

    @Test(arguments: ["password", "passport number"], [ComparisonDelivery.Role.first, .second, .answer])
    func joiningSelectedPartsNeverCreatesAnUncheckedField(_ field: String, _ role: ComparisonDelivery.Role) async throws {
        let peer = try ResearchPeer()
        let draft = peer.draft, workspace = peer.workspace
        defer { workspace.home.disconnect() }
        peer.enableComparison()
        peer.state.researchSubagentVersion = ComparisonDelivery.reviewVersion
        try await peer.start()
        try await peer.choosePair()
        draft.question = "\(field)\n分隔行\n: AB1234567"
        draft.setSubagents(true, in: workspace)
        var scope = try #require(draft.comparisonDraft)
        switch role {
        case .first: scope.choices = [.firstAndMain, .main, .firstAndMain]
        case .second: scope.choices = [.secondAndMain, .main, .secondAndMain]
        case .answer: scope.choices = [.main, .withheld, .main]
        case .planning:
            Issue.record("Planning never receives a question segment")
            return
        }
        let delivery = try #require(scope.delivery)
        try #require(ModelContent.classify(draft.question) == .ordinary)
        try #require(delivery.conditions.allSatisfy { ModelContent.classify($0.text) == .ordinary })
        try #require(ModelContent.classify(delivery.question(for: role)) != .ordinary)
        draft.updateComparisonDraft(scope, id: draft.sharingID, in: workspace)
        try #require(draft.canPrepare(in: workspace))
        await draft.prepare(in: workspace)
        #expect(draft.failure != nil && draft.review == nil && draft.question == scope.question)
        #expect(peer.previews.isEmpty && peer.comparisonInputs.isEmpty && peer.subagentInputs.isEmpty)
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
        for privateText in ["Private prior chat text T9", "Local question N4", "Local answer P2", "Private Home note D7"] {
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
        #expect(draft.question.isEmpty && draft.pending == nil && peer.selectedRecord == "Private Home note D7")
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

    @Test(arguments: [0, 1, 2, 3, 4, 5])
    func subtaskConsentNeedsAnExplicitChoiceAndAnExactCapability(_ version: Int) async throws {
        let peer = try ResearchPeer()
        let draft = peer.draft, workspace = peer.workspace
        defer { workspace.home.disconnect() }
        peer.enableComparison()
        if version > 0 { peer.state.researchSubagentVersion = version }
        try await peer.start()
        peer.fill()
        draft.setSubagents(true, in: workspace)
        #expect(draft.subagents == nil)
        try await peer.choosePair()
        #expect(draft.subagentsAvailable(in: workspace) == (version == 4))
        #expect(draft.subagents == nil)
        if version != 4 {
            draft.setSubagents(true, in: workspace)
            #expect(draft.subagents == nil && draft.failure != nil && !draft.canPrepare(in: workspace))
            await draft.prepare(in: workspace)
            #expect(peer.comparisonInputs.isEmpty && peer.subagentInputs.isEmpty)
            draft.setSubagents(false, in: workspace)
        }
        let review = try await peer.prepare()
        #expect(review.proposal.subagents == nil)
        await draft.confirm(review, in: workspace)
        #expect(peer.comparisonReceipts == [review] && peer.subagentInputs.isEmpty && peer.subagentReceipts.isEmpty)
    }

    @Test func excludingPlanningStillNeedsRoleApprovalOrAnExplicitDirectPreview() async throws {
        let peer = try ResearchPeer()
        let draft = peer.draft, workspace = peer.workspace
        defer { workspace.home.disconnect() }
        peer.enableComparison()
        peer.state.researchSubagentVersion = ComparisonDelivery.reviewVersion
        try await peer.start()
        try await peer.choosePair()
        let pair = draft.selection(in: workspace)
        draft.question = peer.question + "\nKeep this note hidden from the planner. Birch82."
        draft.setSubagents(true, in: workspace)
        await draft.prepare(in: workspace)
        #expect(!draft.canPrepare(in: workspace) && draft.review == nil)
        #expect(peer.comparisonInputs.isEmpty && peer.subagentInputs.isEmpty)
        var scope = try #require(draft.comparisonDraft)
        for index in scope.choices.indices { scope.choices[index] = .checksAndMain }
        draft.updateComparisonDraft(scope, id: draft.sharingID, in: workspace)
        await draft.prepare(in: workspace)
        let scoped = try #require(draft.review)
        let delivery = try #require(scoped.proposal.delivery)
        #expect(delivery.question(for: .answer).contains("Birch82"))
        #expect(!delivery.question(for: .planning).contains("Birch82"))
        #expect(peer.comparisonInputs.isEmpty && peer.subagentInputs.count == 1)
        draft.edit(keepingSubagents: true)
        draft.setSubagents(false, in: workspace)
        if draft.needsSharingChoice { draft.setSubagents(false, in: workspace) }
        #expect(draft.canPrepare(in: workspace) && draft.failure == nil && draft.review == nil)
        #expect(peer.comparisonInputs.isEmpty && peer.subagentReceipts.isEmpty)
        await draft.prepare(in: workspace)
        #expect(draft.review?.materials == pair && draft.review?.proposal.subagents == nil)
        #expect(peer.comparisonInputs.count == 1 && peer.comparisonReceipts.isEmpty)
    }

    @Test(arguments: ["standalone", "direct", "team"], [
        "补充只给第一位助手看。", "This note is for the first reviewer only.",
        "只在本地模型处理下列信息，不要请求云模型。", "Do not use subtasks.", "Compare the two tides.",
        "比较两份检查报告。", "Explain the diagnosis in English."
    ])
    func previewFollowsTheSelectedRouteAndRecipients(_ mode: String, _ note: String) async throws {
        let peer = try ResearchPeer()
        let draft = peer.draft, workspace = peer.workspace
        defer { workspace.home.disconnect() }
        peer.enableComparison()
        peer.state.researchSubagentVersion = ComparisonDelivery.reviewVersion
        try await peer.start()
        if mode == "standalone" { peer.fill() }
        else { try await peer.choosePair() }
        let pair = draft.selection(in: workspace)
        draft.question = peer.question + "\n" + note
        if mode == "team" {
            draft.setSubagents(true, in: workspace)
            var scope = try #require(draft.comparisonDraft)
            try #require(scope.slots == [peer.question, note])
            #expect(scope.choices.allSatisfy { $0 == nil })
            await draft.prepare(in: workspace)
            #expect(draft.review == nil && peer.subagentInputs.isEmpty)
            scope.choices = [.checksAndMain, .secondAndMain]
            draft.updateComparisonDraft(scope, id: draft.sharingID, in: workspace)
        }
        #expect(!draft.audienceConflict && !draft.localDeliveryConflict && !draft.delegationConflict)
        await draft.prepare(in: workspace)
        let review = try #require(draft.review)
        #expect(review.proposal.modelID == peer.model.id && draft.canConfirm(review, in: workspace))
        #expect(peer.previews.count + peer.comparisonInputs.count + peer.subagentInputs.count == 1)
        if mode == "team" {
            #expect(review.materials == pair && peer.subagentInputs == [review.proposal])
            let delivery = try #require(review.proposal.delivery)
            #expect(!delivery.question(for: .planning).contains(note))
            #expect(!delivery.question(for: .first).contains(note))
            #expect(delivery.question(for: .second).contains(note))
            #expect(delivery.question(for: .answer).contains(note))
        } else {
            #expect(review.proposal.question == draft.question && review.proposal.delivery == nil)
            if mode == "standalone" {
                #expect(review.materials == nil && peer.previews == [review.proposal])
            } else {
                #expect(review.materials == pair && peer.comparisonInputs == [review.proposal])
            }
        }
        draft.question = note
        await draft.confirm(review, in: workspace)
        #expect(peer.confirmations.isEmpty && peer.comparisonReceipts.isEmpty && peer.subagentReceipts.isEmpty)
    }

    @Test(arguments: [false, true], ["Only use a local model for this request.", "诊断构建失败"])
    func sourceLocalOnlyComesFromTheVerifiedSource(_ localOnly: Bool, _ text: String) async throws {
        let peer = try ResearchPeer()
        let draft = peer.draft, workspace = peer.workspace
        defer { workspace.home.disconnect() }
        peer.enableComparison(first: text, localOnly: localOnly)
        try await peer.start()
        peer.fill()
        draft.setComparing(true, in: workspace)
        draft.query = "tide"
        await draft.search(in: workspace)
        for material in peer.materials.prefix(2) { draft.toggle(material, in: workspace) }
        await draft.prepare(in: workspace)
        if localOnly {
            #expect(draft.candidates(in: workspace).isEmpty && draft.selection(in: workspace).isEmpty)
            #expect(draft.review == nil && peer.comparisonInputs.isEmpty)
        } else {
            #expect(draft.review?.materials == Array(peer.materials.prefix(2)))
            #expect(peer.comparisonInputs.count == 1)
        }
        #expect(peer.previews.isEmpty && peer.subagentInputs.isEmpty && peer.comparisonReceipts.isEmpty)
    }

    @Test(arguments: [false, true], [false, true])
    func hostRestrictedAudienceRefusalKeepsTheReviewedPair(_ team: Bool, _ atConfirm: Bool) async throws {
        let peer = try ResearchPeer()
        let draft = peer.draft, workspace = peer.workspace
        defer { workspace.home.disconnect() }
        peer.enableComparison()
        peer.state.researchSubagentVersion = ComparisonDelivery.reviewVersion
        try await peer.start()
        try await peer.choosePair()
        let pair = draft.selection(in: workspace)
        draft.question += "\nAn unrelated second part."
        let restriction = ServerError.response(status: 422, message: "Remove restricted notes before comparing these messages.")
        if atConfirm { peer.confirmationIssue = restriction }
        else { peer.previewIssue = restriction }
        if team { try peer.allowChecks() }
        await draft.prepare(in: workspace)
        if atConfirm {
            let review = try #require(draft.review)
            await draft.confirm(review, in: workspace)
            #expect(!draft.canConfirm(review, in: workspace))
        }
        #expect((team ? draft.delegationConflict : draft.audienceConflict) && draft.failure != nil)
        #expect(draft.pending == nil && draft.review == nil)
        #expect(draft.selection(in: workspace) == pair && draft.subagents == (team ? .v2 : nil))
        if !team { draft.setSubagents(true, in: workspace) }
        var edit = try #require(draft.comparisonDraft)
        try #require(edit.choices.count == 2)
        edit.choices = [.checksAndMain, .withheld]
        draft.updateComparisonDraft(edit, id: draft.sharingID, in: workspace)
        #expect(draft.audienceConflict && !draft.canPrepare(in: workspace))
        await draft.prepare(in: workspace)
        draft.setSubagents(!team, in: workspace)
        draft.question += " "
        await draft.prepare(in: workspace)
        #expect(!draft.canPrepare(in: workspace) && draft.selection(in: workspace) == pair)
        #expect(peer.comparisonInputs.count + peer.subagentInputs.count == 1)
        #expect(peer.state.research?.isEmpty == true)
        draft.question = "Compare only the shared measurements."
        draft.setSubagents(false, in: workspace)
        #expect(draft.canPrepare(in: workspace) && draft.failure == nil)
    }

    @Test(arguments: [false, true])
    func aHostLocalOnlyRefusalCannotBeClearedByUncheckingSubtasks(_ enabled: Bool) async throws {
        let peer = try ResearchPeer()
        let draft = peer.draft, workspace = peer.workspace
        defer { workspace.home.disconnect() }
        peer.enableComparison()
        peer.state.researchSubagentVersion = ComparisonDelivery.reviewVersion
        peer.previewIssue = .response(status: 400, message: "Select a local model to process this message.")
        try await peer.start()
        try await peer.choosePair()
        if enabled { try peer.allowChecks() }
        await draft.prepare(in: workspace)
        if enabled {
            draft.setSubagents(false, in: workspace)
            await draft.prepare(in: workspace)
        }
        #expect(draft.failure != nil && draft.review == nil && !draft.delegationConflict)
        #expect(peer.subagentInputs.count == (enabled ? 1 : 0))
        #expect(peer.comparisonInputs.count == (enabled ? 0 : 1))
        #expect(draft.localDeliveryConflict && !draft.canPrepare(in: workspace))
        #expect(draft.selection(in: workspace).count == 2)
        draft.question = "Compare the totals. Do not place an order."
        if draft.needsSharingChoice { draft.setSubagents(false, in: workspace) }
        #expect(draft.canPrepare(in: workspace) && !draft.localDeliveryConflict && draft.failure == nil)
        #expect(peer.comparisonReceipts.isEmpty && peer.subagentReceipts.isEmpty)
    }

    @Test(arguments: [false, true])
    func legacySharingNoticeRequiresAnActualPreviewRefusal(_ checks: Bool) async throws {
        let peer = try ResearchPeer()
        let draft = peer.draft, workspace = peer.workspace
        defer { workspace.home.disconnect() }
        peer.enableComparison()
        peer.state.researchSubagentVersion = ComparisonDelivery.reviewVersion
        try await peer.start()
        try await peer.choosePair()
        if checks { try peer.allowChecks() }
        let selected = draft.selection(in: workspace)
        let question = draft.question
        peer.previewIssue = .response(status: 400, message: "Nothing was sent to the cloud. Specify which turns to exclude, or remove previous sources and use only this message.")
        #expect(draft.failure == nil)
        await draft.prepare(in: workspace)
        #expect(draft.review == nil && draft.failure != nil)
        #expect(draft.question == question && draft.selection(in: workspace) == selected)
        #expect(!draft.localDeliveryConflict && !draft.delegationConflict)
        #expect(peer.comparisonInputs.count + peer.subagentInputs.count == 1)
        peer.previewIssue = nil
        await draft.prepare(in: workspace)
        #expect(draft.review?.proposal.subagents == (checks ? .v2 : nil))
        #expect(draft.review?.materials == selected && draft.failure == nil)
        #expect(peer.comparisonReceipts.isEmpty && peer.subagentReceipts.isEmpty)
    }

    @Test func inlineSourcesRequireAnotherExplicitReview() async throws {
        let peer = try ResearchPeer()
        let draft = peer.draft, workspace = peer.workspace
        defer { workspace.home.disconnect() }
        peer.enableComparison()
        peer.state.researchSubagentVersion = ComparisonDelivery.reviewVersion
        peer.previewIssue = .response(status: 422, message: "Separate the shared question from additional material before using comparison subtasks.")
        try await peer.start()
        try await peer.choosePair()
        try peer.allowChecks()
        await draft.prepare(in: workspace)
        #expect(draft.subagents == .v2 && draft.delegationConflict && draft.failure != nil)
        #expect(draft.review == nil && !draft.canPrepare(in: workspace))
        #expect(peer.subagentInputs.count == 1 && peer.comparisonInputs.isEmpty)
        draft.setSubagents(false, in: workspace)
        peer.previewIssue = nil
        #expect(draft.canPrepare(in: workspace) && draft.review == nil)
        await draft.prepare(in: workspace)
        #expect(draft.review?.proposal.subagents == nil && draft.review?.materials?.count == 2)
        #expect(peer.comparisonReceipts.isEmpty && peer.subagentReceipts.isEmpty)
    }

    @Test(arguments: [false, true])
    func conflictPreservesBothChoicesUntilTheUserDecides(_ edit: Bool) async throws {
        let peer = try ResearchPeer()
        let draft = peer.draft, workspace = peer.workspace
        defer { workspace.home.disconnect() }
        peer.enableComparison()
        peer.state.researchSubagentVersion = ComparisonDelivery.reviewVersion
        peer.delegationConflict = true
        try await peer.start()
        try await peer.choosePair()
        try peer.allowChecks()
        await draft.prepare(in: workspace)
        #expect(draft.delegationConflict && draft.failure != nil && draft.review == nil)
        #expect(draft.subagents == .v2 && draft.selection(in: workspace).count == 2)
        #expect(!draft.canPrepare(in: workspace))
        await draft.prepare(in: workspace)
        #expect(peer.subagentInputs.count == 1 && peer.subagentReceipts.isEmpty)
        if edit {
            draft.question += " Compare directly."
            #expect(draft.needsSharingChoice && !draft.canPrepare(in: workspace))
        }
        draft.setSubagents(false, in: workspace)
        #expect(!draft.delegationConflict && draft.failure == nil && draft.subagents == nil)
        #expect(draft.canPrepare(in: workspace) && draft.review == nil && peer.comparisonReceipts.isEmpty)
        await draft.prepare(in: workspace)
        #expect(draft.review?.proposal.subagents == nil && draft.review?.materials?.count == 2)
        #expect(peer.comparisonReceipts.isEmpty && peer.subagentReceipts.isEmpty)
    }

    @Test(arguments: ["question", "source", "model", "chat", "capability", "close", "unchecked", "budget"])
    func changedOrUnverifiableScopeCannotSendThePreviouslyReviewedSubtasks(_ change: String) async throws {
        let peer = try ResearchPeer()
        let draft = peer.draft, workspace = peer.workspace
        defer { workspace.home.disconnect() }
        peer.enableComparison()
        peer.state.researchSubagentVersion = ComparisonDelivery.reviewVersion
        try await peer.start()
        try await peer.choosePair()
        try peer.allowChecks()
        peer.alterConsent = change == "budget"
        await draft.prepare(in: workspace)
        #expect(peer.subagentInputs.first?.subagents == .v2)
        if change == "budget" {
            #expect(draft.review == nil && draft.failure != nil && draft.subagents == nil)
        } else {
            let review = try #require(draft.review)
            try #require(draft.canConfirm(review, in: workspace))
            switch change {
            case "question": draft.question += " New scope."
            case "source": draft.toggle(peer.materials[0], in: workspace)
            case "model": draft.modelID = UUID()
            case "chat": draft.chatID = UUID()
            case "capability":
                peer.state.researchSubagentVersion = nil
                await workspace.home.refresh()
                #expect(!draft.canConfirm(review, in: workspace))
                draft.recover(in: workspace)
            case "close": draft.close()
            default: draft.setSubagents(false, in: workspace)
            }
            await draft.confirm(review, in: workspace)
            #expect(draft.review == nil && draft.subagents == nil)
        }
        #expect(peer.subagentReceipts.isEmpty && peer.comparisonInputs.isEmpty && peer.previews.isEmpty)
    }

    @Test(arguments: ["lost", "rejected", "stripped", "cancel"])
    func subtaskConfirmationCannotFallBackOrRepeat(_ outcome: String) async throws {
        let peer = try ResearchPeer()
        let draft = peer.draft, workspace = peer.workspace
        defer { workspace.home.disconnect() }
        peer.enableComparison()
        peer.state.researchSubagentVersion = ComparisonDelivery.reviewVersion
        try await peer.start()
        try await peer.choosePair()
        try peer.allowChecks()
        let review = try await peer.prepare()
        #expect(review.proposal.subagents == .v2 && review.materials == Array(peer.materials.prefix(2)))
        let wire = String(decoding: try AppJSON.encoder().encode(review), as: UTF8.self)
        for withheld in ["Private prior chat", "Local question", "Local answer", "Private Home note", "Outer buoy"] {
            #expect(!wire.contains(withheld))
        }
        peer.lostResponse = outcome == "lost"
        peer.stripReceipt = outcome == "stripped"
        peer.reject = outcome == "rejected"
        await draft.confirm(review, in: workspace)
        await draft.confirm(review, in: workspace)
        await draft.check(in: workspace)
        #expect(peer.subagentReceipts == [review] && draft.subagents == nil)
        #expect(peer.comparisonReceipts.isEmpty && peer.confirmations.isEmpty)
        switch outcome {
        case "stripped":
            #expect(draft.pending == review.proposal.requestID && !draft.canPrepare(in: workspace))
        case "rejected":
            #expect(draft.pending == nil && draft.failure != nil && draft.question == peer.question)
        default:
            let task = try #require(draft.selected(in: workspace))
            #expect(task.subagents == .v2 && task.requestsSent == 2 && draft.pending == nil)
            if outcome == "cancel" {
                await draft.cancel(task.reference, in: workspace)
                #expect(peer.cancellations == [task.reference] && draft.selected(in: workspace)?.status == .cancelled)
            }
        }
    }

    @Test(arguments: ["accepted", "lost", "pending", "back", "cancelComparison", "unsupported"])
    func scopedComparisonDoesNotSendOrEraseUnselectedDraftText(_ mode: String) async throws {
        let peer = try ResearchPeer()
        let draft = peer.draft, workspace = peer.workspace
        defer { workspace.home.disconnect() }
        peer.enableComparison()
        peer.state.researchSubagentVersion = ComparisonDelivery.reviewVersion
        try await peer.start()
        try await peer.choosePair()
        let original = peer.question + "\n\nBirch82."
        draft.question = original
        draft.setSubagents(true, in: workspace)
        var scope = try #require(draft.comparisonDraft)
        let id = draft.sharingID
        try #require(scope.choices.count >= 2 && scope.delivery == nil)
        scope.shareAll()
        let last = scope.choices.count - 1
        scope.choices[last] = .withheld
        draft.updateComparisonDraft(scope, id: id, in: workspace)
        try #require(scope.hasWithheld && draft.canPrepare(in: workspace))
        if mode == "unsupported" { peer.previewIssue = .response(status: 404, message: "Unsupported") }
        await draft.prepare(in: workspace)
        try #require(peer.subagentInputs.count == 1 && peer.comparisonInputs.isEmpty && peer.previews.isEmpty)
        let submitted = try #require(peer.subagentInputs.first)
        let wire = try AppJSON.encoder().encode(submitted)
        #expect(!String(decoding: wire, as: UTF8.self).contains("Birch82"))
        #expect(submitted.question == scope.delivery?.question(for: .answer) && submitted.delivery == scope.delivery)
        #expect(submitted.delivery?.conditions.map(\.text) == [peer.question])
        if mode == "unsupported" {
            #expect(draft.review == nil && draft.failure != nil && !draft.canPrepare(in: workspace))
            await draft.prepare(in: workspace)
            #expect(peer.comparisonInputs.isEmpty && peer.subagentInputs.count == 1)
        } else {
            let review = try #require(draft.review)
            if mode == "cancelComparison" {
                draft.edit(keepingSubagents: true)
                draft.setComparing(false, in: workspace)
                #expect(!draft.comparing && draft.needsSharingChoice && !draft.canPrepare(in: workspace))
                await draft.prepare(in: workspace)
                #expect(peer.previews.isEmpty && peer.comparisonInputs.isEmpty && peer.subagentReceipts.isEmpty)
            } else if mode == "back" {
                draft.edit(keepingSubagents: true)
                #expect(draft.comparisonDraft == scope)
                draft.setSubagents(false, in: workspace)
                #expect(draft.needsSharingChoice && !draft.canPrepare(in: workspace))
                await draft.prepare(in: workspace)
                draft.setSubagents(true, in: workspace)
                draft.updateComparisonDraft(scope, id: id, in: workspace)
                #expect(draft.sharingID != id && draft.comparisonDraft?.delivery == nil)
                await draft.confirm(review, in: workspace)
                #expect(peer.subagentReceipts.isEmpty && peer.comparisonInputs.isEmpty)
            } else {
                peer.lostResponse = mode == "lost"
                peer.stripReceipt = mode == "pending"
                await draft.confirm(review, in: workspace)
                await draft.confirm(review, in: workspace)
                #expect(peer.subagentReceipts == [review])
                let receipt = try AppJSON.encoder().encode(peer.subagentReceipts)
                #expect(!String(decoding: receipt, as: UTF8.self).contains("Birch82"))
                if mode == "pending" {
                    #expect(draft.pending == submitted.requestID && draft.submittedQuestion == submitted.question)
                } else {
                    #expect(draft.selected(in: workspace)?.reference.requestID == submitted.requestID)
                    draft.navigate(.compose)
                    #expect(draft.needsSharingChoice && !draft.canPrepare(in: workspace))
                }
            }
        }
        #expect(draft.question.utf8.elementsEqual(original.utf8) && peer.comparisonReceipts.isEmpty)
    }

    @Test func separateChecksPreserveChoicesAcrossModesAndReopenFromTheHostReceipt() async throws {
        let peer = try ResearchPeer()
        let draft = peer.draft, workspace = peer.workspace
        defer { workspace.home.disconnect() }
        peer.enableComparison()
        peer.state.researchSubagentVersion = ComparisonDelivery.reviewVersion
        peer.state.researchSeparateChecks = true
        try await peer.start()
        try await peer.choosePair()
        let pair = draft.selection(in: workspace)
        await draft.prepare(in: workspace)
        let direct = try #require(draft.review)
        #expect(direct.proposal.comparisonCost?.contains("1") == true)
        draft.edit()
        draft.question = peer.question + "\n\nCheck the date.\n\nBirch82."
        draft.setSubagents(true, in: workspace)
        var shared = try #require(draft.comparisonDraft)
        try #require(!shared.separateChecks && shared.choices.count == 3)
        shared.choices = [.checksAndMain, .firstAndMain, .withheld]
        draft.updateComparisonDraft(shared, id: draft.sharingID, in: workspace)
        await draft.prepare(in: workspace)
        let automatic = try #require(draft.review)
        #expect(automatic.proposal.delivery?.separateChecks == false)
        #expect(automatic.proposal.comparisonCost?.contains("2") == true)
        #expect(automatic.proposal.comparisonCost?.contains("4") == true)
        draft.edit(keepingSubagents: true)
        var separate = shared
        separate.separateChecks = true
        for choice in [separate, shared, separate] {
            draft.updateComparisonDraft(choice, id: draft.sharingID, in: workspace)
            #expect(draft.comparisonDraft == choice && draft.selection(in: workspace) == pair)
        }
        await draft.prepare(in: workspace)
        let review = try #require(draft.review)
        let delivery = try #require(review.proposal.delivery)
        #expect(delivery.separateChecks && delivery.version == 5 && review.proposal.subagents == .v2)
        #expect(review.proposal.comparisonCost?.contains("3") == true)
        #expect(review.proposal.question == automatic.proposal.question && review.materials == pair)
        #expect(delivery.question(for: .first).contains("Check the date."))
        #expect(!delivery.question(for: .second).contains("Check the date."))
        let wire = try AppJSON.encoder().encode(review)
        #expect(!String(decoding: wire, as: UTF8.self).contains("Birch82"))
        await draft.confirm(automatic, in: workspace)
        #expect(peer.subagentReceipts.isEmpty && draft.canConfirm(review, in: workspace))
        peer.lostResponse = true
        peer.reportedRequests = 3
        peer.status = .completed
        await draft.confirm(review, in: workspace)
        let task = try #require(draft.selected(in: workspace))
        #expect(task.requestsSent == 3 && draft.question.contains("Birch82"))
        draft.close()
        peer.state.researchSeparateChecks = nil
        await workspace.home.refresh()
        draft.show(in: workspace)
        draft.select(task.reference, in: workspace)
        await draft.loadDetail(in: workspace)
        #expect(draft.report(in: workspace)?.summary == task)
        #expect(draft.report(in: workspace)?.materials == pair)
        #expect(draft.report(in: workspace)?.comparisonRecord == nil)
        #expect(peer.subagentReceipts == [review] && peer.comparisonReceipts.isEmpty)
    }

    @Test(arguments: ["before", "during", "after", "restored", "downgrade", "old", "false"])
    func separateChecksCannotBecomeAutomaticWithoutAnotherChoice(_ phase: String) async throws {
        let peer = try ResearchPeer()
        let draft = peer.draft, workspace = peer.workspace
        defer { workspace.home.disconnect() }
        peer.enableComparison()
        peer.state.researchSubagentVersion = ComparisonDelivery.reviewVersion
        peer.state.researchSeparateChecks = phase == "old" ? nil : phase != "false"
        try await peer.start()
        try await peer.choosePair()
        try peer.allowChecks()
        let pair = draft.selection(in: workspace)
        let saved = try #require(draft.comparisonDraft)
        let originalID = draft.sharingID
        var separate = saved
        separate.separateChecks = true
        draft.updateComparisonDraft(separate, id: originalID, in: workspace)
        if phase == "downgrade" {
            peer.replacementDelivery = saved.delivery
            await draft.prepare(in: workspace)
            #expect(draft.review == nil && draft.failure != nil && draft.needsSharingChoice)
            #expect(peer.subagentInputs.count == 1 && peer.subagentReceipts.isEmpty)
            #expect(peer.comparisonInputs.isEmpty && !draft.canPrepare(in: workspace))
            return
        }
        if phase != "old" && phase != "false" {
            try #require(draft.separateChecksAvailable(in: workspace) && draft.canPrepare(in: workspace))
            peer.pausePreview = phase == "during"
            let work = Task { if phase != "before" { await draft.prepare(in: workspace) } }
            if peer.pausePreview { try await peer.waitFor { peer.delayedPreview != nil } }
            else { await work.value }
            let stale = draft.review
            if phase == "after" || phase == "restored" { try #require(stale != nil) }
            peer.state.researchSeparateChecks = nil
            await workspace.home.refresh()
            if let stale { #expect(!draft.canConfirm(stale, in: workspace)) }
            if phase == "after" {
                // The old picker may reset before the sheet observes the downgrade.
                draft.updateComparisonDraft(saved, id: originalID, in: workspace)
                #expect(draft.needsCheckChoice && draft.comparisonDraft == separate)
            }
            draft.recover(in: workspace)
            if peer.pausePreview {
                peer.pausePreview = false
                peer.delayedPreview?.resume()
                await work.value
            }
            if let stale { await draft.confirm(stale, in: workspace) }
        }
        #expect(!draft.separateChecksAvailable(in: workspace))
        let attempts = peer.subagentInputs.count
        draft.updateComparisonDraft(saved, id: originalID, in: workspace)
        await draft.prepare(in: workspace)
        #expect(draft.review == nil && draft.needsCheckChoice && !draft.canPrepare(in: workspace))
        #expect(peer.subagentInputs.count == attempts && peer.subagentReceipts.isEmpty)
        #expect(peer.comparisonInputs.isEmpty && draft.selection(in: workspace) == pair)
        if phase == "restored" {
            peer.state.researchSeparateChecks = true
            await workspace.home.refresh()
            draft.recover(in: workspace)
            #expect(!draft.canPrepare(in: workspace))
        }
        draft.chooseChecks(separately: phase == "restored", in: workspace)
        #expect(draft.comparisonDraft?.choices == saved.choices && draft.selection(in: workspace) == pair)
        await draft.prepare(in: workspace)
        let next = try #require(draft.review)
        #expect(next.proposal.delivery?.separateChecks == (phase == "restored"))
        #expect(peer.subagentInputs.count == attempts + 1 && peer.subagentReceipts.isEmpty)
    }

    @Test func scopedComparisonCannotReplaceTheOriginalDraft() async throws {
        let peer = try ResearchPeer()
        let draft = peer.draft, workspace = peer.workspace
        defer { workspace.home.disconnect() }
        peer.enableComparison()
        peer.state.researchSubagentVersion = ComparisonDelivery.reviewVersion
        try await peer.start()
        try await peer.choosePair()
        draft.question = peer.question + "\nCheck café hours."
        draft.setSubagents(true, in: workspace)
        let fresh = try #require(draft.comparisonDraft)
        for mode: ComparisonDelivery.Mode in [.home, .inline] {
            let text = mode == .home ? draft.question.decomposedStringWithCanonicalMapping : draft.question
            var replacement = ComparisonDraft(question: text, originals: fresh.originals, mode: mode)
            replacement.shareAll()
            draft.updateComparisonDraft(replacement, id: draft.sharingID, in: workspace)
            #expect(draft.comparisonDraft == fresh && !draft.canPrepare(in: workspace))
            await draft.prepare(in: workspace)
        }
        #expect(peer.previews.isEmpty && peer.comparisonInputs.isEmpty && peer.subagentInputs.isEmpty)
    }

    @Test func scopedComparisonRejectsReassignedRecipientsWithTheSameFinalQuestion() async throws {
        let peer = try ResearchPeer()
        let draft = peer.draft, workspace = peer.workspace
        defer { workspace.home.disconnect() }
        peer.enableComparison()
        peer.state.researchSubagentVersion = ComparisonDelivery.reviewVersion
        try await peer.start()
        try await peer.choosePair()
        draft.question = peer.question + "\n\nCheck the time of day."
        try peer.allowChecks()
        var different = try #require(draft.comparisonDraft)
        let original = try #require(different.delivery)
        try #require(different.choices.count >= 2)
        different.choices[1] = .firstAndMain
        let replacement = try #require(different.delivery)
        try #require(original != replacement && replacement.question(for: .answer) == original.question(for: .answer))
        peer.replacementDelivery = replacement
        await draft.prepare(in: workspace)
        #expect(draft.review == nil && draft.failure != nil && draft.needsSharingChoice)
        #expect(peer.subagentInputs.first?.delivery == original)
        #expect(peer.subagentReceipts.isEmpty && peer.comparisonInputs.isEmpty)
    }

    @Test(arguments: [1, 2, 4])
    func previouslyApprovedV1ChecksRemainReadable(_ hostVersion: Int) async throws {
        let peer = try ResearchPeer()
        let draft = peer.draft, workspace = peer.workspace
        defer { workspace.home.disconnect() }
        peer.enableComparison()
        peer.state.researchSubagentVersion = hostVersion
        peer.status = .completed
        try await peer.start()
        peer.fill()
        let materials = Array(peer.materials.prefix(2))
        let route = try #require(workspace.state.researchRoute(peer.model.id))
        let proposal = HomeResearchProposal(workspaceID: peer.state.workspaceID, requestID: UUID(),
            chatID: peer.chat.id, modelID: peer.model.id, question: peer.question,
            sources: materials.map(\.source), subagents: .v1)
        peer.reportSources = materials
        let summary = peer.record(.init(proposal: proposal, token: UUID(), chatTitle: peer.chat.title,
            route: route, contextRevision: 13, preferenceRevision: workspace.state.settings.preferenceRevision,
            materials: materials))
        await workspace.home.refresh()
        draft.select(summary.reference, in: workspace)
        await draft.loadDetail(in: workspace)
        #expect(draft.report(in: workspace)?.summary.subagents == .v1)
        #expect(draft.report(in: workspace)?.materials == materials && peer.reads == [summary.reference])
        #expect(peer.subagentInputs.isEmpty && peer.subagentReceipts.isEmpty)
    }

    @Test func homeShowsOnlyTheTwoChecksForTheConfirmedMessagesAndAttempt() async throws {
        let peer = try ResearchPeer()
        let draft = peer.draft, workspace = peer.workspace
        defer { workspace.home.disconnect() }
        peer.enableComparison()
        peer.state.researchSubagentVersion = ComparisonDelivery.reviewVersion
        try await peer.start()
        try await peer.choosePair()
        try peer.allowChecks()
        let review = try await peer.prepare()
        await draft.confirm(review, in: workspace)
        let job = try #require(draft.selected(in: workspace))
        var task = try #require(workspace.state.tasks.first)
        task.followUpAttemptID = UUID()
        let id = job.reference.workspaceID
        var event = TaskProgress(workspaceID: id, taskID: task.id, chatID: job.chatID,
                                 originMessageID: job.inputMessageID, attemptID: task.followUpAttemptID,
                                 sequence: 1, status: .running, phase: .searching, verified: 0, missing: 0, date: .now)
        let one = SubagentProgress(id: UUID(), ordinal: 1, local: false, source: .document, sourceOrdinal: 2)
        let two = SubagentProgress(id: UUID(), ordinal: 2, local: false, source: .document, sourceOrdinal: 1)
        event.subagents = [one, two]
        #expect(job.checks(event, task: task, workspace: id) == [one, two])
        #expect(job.checks(event, task: task, workspace: UUID()) == nil)
        #expect(event.cancellation(of: two, displayed: event, task: task, workspace: id)?.round == 1)
        for source in [1, 2, 3] {
            let kind: SubagentProgress.Source = source == 1 ? .message : .document
            event.subagents = [one, .init(id: UUID(), ordinal: 2, local: false, source: kind, sourceOrdinal: source)]
            #expect(job.checks(event, task: task, workspace: id) == nil)
        }
        event.subagents = [one, two]
        task.followUpAttemptID = UUID()
        #expect(job.checks(event, task: task, workspace: id) == nil)
    }

    @Test func comparisonUsesOnlyTheTwoVerifiedOriginalsAndNeverRetriesAnUncertainConfirmation() async throws {
        let peer = try ResearchPeer()
        let draft = peer.draft, workspace = peer.workspace
        defer { workspace.home.disconnect() }
        peer.enableComparison()
        try await peer.start()
        try await peer.choosePair()
        let pair = Array(peer.materials.prefix(2))
        #expect(peer.searches.map(\.query) == ["tide"])
        draft.toggle(peer.materials[2], in: workspace)
        #expect(draft.selection(in: workspace) == pair)
        draft.toggle(pair[1], in: workspace)
        await draft.prepare(in: workspace)
        #expect(!draft.canPrepare(in: workspace) && peer.comparisonInputs.isEmpty)
        draft.query = "Port"
        #expect(draft.candidates(in: workspace).isEmpty && draft.selection(in: workspace) == [pair[0]])
        draft.toggle(pair[1], in: workspace)
        #expect(draft.selection(in: workspace).count == 1)
        await draft.search(in: workspace)
        draft.toggle(pair[1], in: workspace)
        let review = try await peer.prepare()
        #expect(review.materials == pair && review.proposal.sources == pair.map(\.source))
        let proposal = String(decoding: try AppJSON.encoder().encode(review.proposal), as: UTF8.self)
        #expect(!proposal.contains("Port") && !proposal.contains("Café"))
        let wire = String(decoding: try AppJSON.encoder().encode(review), as: UTF8.self)
        for withheld in ["Private prior chat", "Local question", "Local answer", "Private Home note", "Outer buoy"] {
            #expect(!wire.contains(withheld))
        }
        peer.status = .completed
        peer.lostResponse = true
        await draft.confirm(review, in: workspace)
        await draft.confirm(review, in: workspace)
        #expect(peer.comparisonReceipts == [review] && peer.previews.isEmpty && peer.confirmations.isEmpty)
        #expect(draft.pending == nil && draft.selection(in: workspace).isEmpty)
        let job = try #require(draft.selected(in: workspace))
        draft.close()
        try await peer.start()
        draft.select(job.reference, in: workspace)
        await draft.loadDetail(in: workspace)
        #expect(draft.report(in: workspace)?.materials == pair)
        for material in pair {
            let link = await draft.source(material, in: workspace)
            #expect(link?.chat == material.source.chat && link?.message == material.source.id)
        }
        peer.reportSources = Array(pair.reversed())
        let changed = await draft.source(pair[0], in: workspace)
        #expect(changed == nil && draft.report(in: workspace) == nil)
        #expect(peer.comparisonReceipts == [review])
    }

    @Test(arguments: ["order", "missing", "duplicate", "textBytes", "title", "signature"])
    func reviewMustMatchTheExactOrderedSources(_ change: String) async throws {
        let peer = try ResearchPeer()
        let draft = peer.draft, workspace = peer.workspace
        defer { workspace.home.disconnect() }
        peer.enableComparison()
        try await peer.start()
        try await peer.choosePair()
        let first = peer.materials[0], second = peer.materials[1]
        switch change {
        case "order": peer.response = [second, first]
        case "missing": peer.response = [first]
        case "duplicate": peer.response = [first, first]
        case "textBytes":
            let equivalent = first.text.decomposedStringWithCanonicalMapping
            #expect(equivalent == first.text && !equivalent.utf8.elementsEqual(first.text.utf8))
            peer.response = [.init(source: first.source, title: first.title, text: equivalent), second]
        case "title":
            peer.response = [.init(source: first.source, title: second.title, text: first.text), second]
        default:
            peer.response = [.init(source: first.source.unsigned, title: first.title, text: first.text), second]
        }
        await draft.prepare(in: workspace)
        #expect(draft.review == nil && draft.comparing && !draft.canPrepare(in: workspace))
        #expect(draft.question == peer.question && draft.failure != nil)
        #expect(peer.previews.isEmpty && peer.confirmations.isEmpty && peer.comparisonReceipts.isEmpty)
    }

    @Test(arguments: ["homeRevision", "stateRevision", "revoked", "recheck", "chat", "model", "reconnect", "close"])
    func losingEvidenceNeverDowngradesAComparisonToAQuestion(_ change: String) async throws {
        let peer = try ResearchPeer()
        let draft = peer.draft, workspace = peer.workspace
        defer { workspace.home.disconnect() }
        peer.enableComparison()
        try await peer.start()
        try await peer.choosePair()
        let review = try await peer.prepare()
        switch change {
        case "homeRevision":
            peer.advance()
            await workspace.home.refresh()
        case "stateRevision": workspace.state.revision += 1
        case "revoked":
            peer.state.researchComparison = nil
            await workspace.home.refresh()
        case "recheck":
            peer.advance()
            workspace.home.observe(peer.state.revision)
        case "chat": draft.chatID = peer.materials[0].source.chat
        case "model": draft.modelID = nil
        case "reconnect": try await peer.start()
        default:
            draft.close()
            draft.show(in: workspace)
        }
        #expect(draft.candidates(in: workspace).isEmpty && draft.selection(in: workspace).isEmpty)
        #expect(!draft.canConfirm(review, in: workspace))
        draft.recover(in: workspace)
        if change == "recheck" { try await peer.waitFor { workspace.home.snapshot == peer.state } }
        await draft.confirm(review, in: workspace)
        peer.fill()
        await draft.prepare(in: workspace)
        #expect(draft.comparing && draft.review == nil && draft.question == peer.question)
        #expect(peer.comparisonReceipts.isEmpty && peer.previews.isEmpty)
        draft.setComparing(false, in: workspace)
        await draft.prepare(in: workspace)
        #expect(peer.previews.count == 1 && draft.review?.proposal.sources == nil)
    }

    @Test(arguments: ["query", "closed", "reconnected", "edited", "revoked", "cancelled"])
    func lateMaterialOrReviewCannotRepopulateTheDraft(_ change: String) async throws {
        let peer = try ResearchPeer()
        let draft = peer.draft, workspace = peer.workspace
        defer { workspace.home.disconnect() }
        peer.enableComparison()
        try await peer.start()
        let searching = ["query", "closed", "reconnected"].contains(change)
        if searching {
            peer.fill()
            draft.setComparing(true, in: workspace)
            draft.query = "tide"
            peer.pauseSearch = true
        } else {
            try await peer.choosePair()
            peer.pausePreview = true
        }
        let request = Task {
            if searching { await draft.search(in: workspace) }
            else { await draft.prepare(in: workspace) }
        }
        try await peer.waitFor { peer.delayedSearch != nil || peer.delayedPreview != nil }
        switch change {
        case "query": draft.query = "Port"; draft.query = "tide"
        case "closed": draft.close(); draft.show(in: workspace)
        case "reconnected": try await peer.start()
        case "edited": draft.question += " New constraints."
        case "revoked":
            peer.advance()
            await workspace.home.refresh()
            draft.recover(in: workspace)
        default: draft.setComparing(false, in: workspace)
        }
        peer.delayedSearch?.resume()
        peer.delayedPreview?.resume()
        await request.value
        #expect(draft.question.hasPrefix(peer.question) && draft.review == nil)
        if change != "edited" {
            #expect(draft.selection(in: workspace).isEmpty && draft.candidates(in: workspace).isEmpty)
        }
        #expect(peer.previews.isEmpty && peer.confirmations.isEmpty && peer.comparisonReceipts.isEmpty)
    }

    @Test func sourceLookupRequiresCapabilityAndBoundedExplicitQuery() async throws {
        let peer = try ResearchPeer()
        let draft = peer.draft, workspace = peer.workspace
        defer { workspace.home.disconnect() }
        try await peer.start()
        peer.fill()
        draft.setComparing(true, in: workspace)
        #expect(!draft.comparing && !draft.comparisonAvailable(in: workspace))
        peer.enableComparison()
        peer.advance()
        await workspace.home.refresh()
        draft.setComparing(true, in: workspace)
        for term in [" ", String(repeating: "桐", count: 129), "password: synthetic-only"] {
            draft.query = term
            await draft.search(in: workspace)
        }
        #expect(peer.searches.isEmpty)
        draft.query = String(repeating: "桐", count: 128)
        let first = peer.materials[0]
        peer.materials = [first, first]
        await draft.search(in: workspace)
        #expect(peer.searches.count == 1 && draft.candidates(in: workspace).isEmpty)
        peer.materials = []
        draft.query = "unavailable"
        await draft.search(in: workspace)
        #expect(draft.searched(in: workspace) && draft.candidates(in: workspace).isEmpty)
        #expect(draft.comparing && !draft.canPrepare(in: workspace))
    }

    @Test func revokedSourceIsHiddenImmediatelyAndAStaleDetailCannotRestoreIt() async throws {
        let peer = try ResearchPeer()
        let draft = peer.draft, workspace = peer.workspace
        defer { workspace.home.disconnect() }
        peer.enableComparison()
        try await peer.start()
        try await peer.choosePair()
        let review = try await peer.prepare()
        peer.status = .completed
        await draft.confirm(review, in: workspace)
        await draft.loadDetail(in: workspace)
        try #require(draft.report(in: workspace)?.materials?.count == 2)
        workspace.state.revision += 1
        #expect(draft.report(in: workspace) == nil)
        peer.pauseDetail = true
        let request = Task { await draft.loadDetail(in: workspace) }
        try await peer.waitFor { peer.delayedDetail != nil }
        peer.state.research = []
        peer.advance()
        await workspace.home.refresh()
        peer.delayedDetail?.resume()
        await request.value
        let link = await draft.source(peer.materials[0], in: workspace)
        #expect(link == nil && draft.report(in: workspace) == nil)
        #expect(peer.comparisonReceipts == [review] && peer.reads.count == 2)
    }

    @Test(arguments: [true, false])
    func changingDevicesDropsTheEntireDraftEvenInTheSameWorkspace(_ sameWorkspace: Bool) async throws {
        let peer = try ResearchPeer()
        let other = try ResearchPeer(workspaceID: sameWorkspace ? peer.state.workspaceID : UUID())
        defer { peer.workspace.home.disconnect(); other.workspace.home.disconnect() }
        peer.enableComparison()
        other.enableComparison()
        try await peer.start()
        try await other.start()
        try await peer.choosePair()
        let review = try await peer.prepare()
        let draft = peer.draft
        draft.show(in: other.workspace)
        #expect(draft.current(in: other.workspace) && draft.question.isEmpty && draft.query.isEmpty)
        #expect(draft.chatID == nil && draft.modelID == nil && !draft.comparing)
        #expect(draft.candidates(in: other.workspace).isEmpty && draft.selection(in: other.workspace).isEmpty)
        await draft.confirm(review, in: other.workspace)
        #expect(peer.comparisonReceipts.isEmpty && other.comparisonReceipts.isEmpty && other.searches.isEmpty)
    }
}
#endif

#if DEBUG
private extension ResearchPeer {
    var supplementalQuestion: String {
        question + "\nDo not show the following supplement to either reviewer.\nCedarDraft719."
    }

    func beginWithheldSupplement() async throws -> ComparisonDraft {
        enableComparison()
        state.researchSubagentVersion = ComparisonDelivery.reviewVersion
        state.researchSeparateChecks = true
        try await start()
        try await choosePair()
        draft.question = supplementalQuestion
        draft.setSubagents(true, in: workspace)
        let scope = try #require(draft.comparisonDraft)
        try #require(scope.slots.count == 3)
        try #require(scope.choices.allSatisfy { $0 == nil })
        try #require(scope.delivery == nil && !draft.canPrepare(in: workspace))
        return scope
    }

    // Inspect the submitted projection, both receipts and the readback.
    // The editing copy itself must stay in the original Home window.
    func verifyWithheldSupplement() throws {
        func check<T: Encodable>(_ value: T) throws {
            let bytes = try AppJSON.encoder().encode(value)
            let text = String(decoding: bytes, as: UTF8.self)
            for hidden in [question, "following supplement", "CedarDraft719"] {
                let found = text.contains(hidden)
                #expect(!found)
            }
        }
        try check(searches)
        try check(subagentInputs)
        try check(subagentReceipts)
        try check(state)
        try check(workspace.state)
        if let report = draft.report(in: workspace) { try check(report) }
        #expect(draft.question.utf8.elementsEqual(supplementalQuestion.utf8))
        #expect(selectedRecord == "Private Home note D7")
        #expect(previews.isEmpty && confirmations.isEmpty && comparisonInputs.isEmpty && comparisonReceipts.isEmpty)
    }
}

extension HomeResearchClientTests {
    @Test(arguments: [false, true])
    func withheldSupplementNeedsExplicitChoicesAndOnlyThePairReachesHistory(_ separate: Bool) async throws {
        let peer = try ResearchPeer()
        let draft = peer.draft, workspace = peer.workspace
        defer { workspace.home.disconnect() }
        var scope = try await peer.beginWithheldSupplement()
        let pair = draft.selection(in: workspace)
        let initialID = draft.sharingID
        await draft.prepare(in: workspace)
        scope.separateChecks = separate
        // A missing choice cannot inherit permission from another part.
        for index in scope.slots.indices {
            scope.withholdAll()
            scope.choices[index] = nil
            #expect(scope.delivery == nil)
            draft.updateComparisonDraft(scope, id: initialID, in: workspace)
            #expect(!draft.canPrepare(in: workspace))
            await draft.prepare(in: workspace)
        }
        try #require(peer.subagentInputs.isEmpty && peer.subagentReceipts.isEmpty)
        scope.withholdAll()
        draft.updateComparisonDraft(scope, id: draft.sharingID, in: workspace)
        try #require(draft.canPrepare(in: workspace) && draft.review == nil)
        #expect(peer.subagentInputs.isEmpty)
        await draft.prepare(in: workspace)
        let review = try #require(draft.review)
        let delivery = try #require(review.proposal.delivery)
        #expect(review.proposal.sources == pair.map(\.source) && review.materials == pair)
        #expect(delivery.originals.isEmpty && delivery.conditions.isEmpty && delivery.separateChecks == separate)
        #expect(delivery.isValid(question: review.proposal.question, originals: pair.map(\.text), mode: .home))
        #expect(peer.subagentInputs == [review.proposal] && peer.subagentReceipts.isEmpty)
        #expect(!draft.canConfirm(review, in: workspace, now: .now.addingTimeInterval(301)))
        try peer.verifyWithheldSupplement()

        peer.status = .completed
        peer.reportedRequests = separate ? 3 : 2
        peer.lostResponse = separate
        await draft.confirm(review, in: workspace)
        await draft.confirm(review, in: workspace)
        let summary = try #require(draft.selected(in: workspace))
        #expect(summary.reference.requestID == review.proposal.requestID && draft.pending == nil)
        #expect(workspace.state.chats.first?.messages.last?.text == review.proposal.question)
        #expect(summary.original(in: workspace.state)?.message == summary.inputMessageID)
        draft.close()
        draft.show(in: workspace)
        #expect(draft.review == nil && draft.comparisonDraft == nil && !draft.canPrepare(in: workspace))
        await draft.confirm(review, in: workspace)
        draft.select(summary.reference, in: workspace)
        await draft.loadDetail(in: workspace)
        let report = try #require(draft.report(in: workspace))
        #expect(report.summary == summary && report.materials == pair && report.question == review.proposal.question)
        #expect(peer.reads == [summary.reference] && peer.subagentReceipts == [review])
        try peer.verifyWithheldSupplement()
    }

    @Test(arguments: ["toggle", "reorder", "reopen", "rewrite"])
    func withheldSupplementDoesNotReviveAnOldChoiceOrReview(_ change: String) async throws {
        let peer = try ResearchPeer()
        let draft = peer.draft, workspace = peer.workspace
        defer { workspace.home.disconnect() }
        var original = try await peer.beginWithheldSupplement()
        original.withholdAll()
        let oldID = draft.sharingID
        draft.updateComparisonDraft(original, id: oldID, in: workspace)
        await draft.prepare(in: workspace)
        let oldReview = try #require(draft.review)
        let pair = draft.selection(in: workspace)
        try #require(pair.count == 2)
        draft.edit(keepingSubagents: true)
        switch change {
        case "toggle":
            draft.setSubagents(false, in: workspace)
            #expect(!draft.canPrepare(in: workspace))
            await draft.prepare(in: workspace)
            #expect(draft.needsSharingChoice && peer.comparisonInputs.isEmpty)
        case "reorder":
            for index in [0, 1] {
                draft.toggle(pair[index], in: workspace)
                draft.toggle(pair[index], in: workspace)
                #expect(!draft.canPrepare(in: workspace))
                if index == 0 { #expect(draft.selection(in: workspace) == Array(pair.reversed())) }
                await draft.prepare(in: workspace)
            }
        case "reopen":
            draft.close()
            draft.show(in: workspace)
            draft.query = "tide"
            await draft.search(in: workspace)
            for material in pair { draft.toggle(material, in: workspace) }
        default:
            draft.question += " Edited."
            draft.question = peer.supplementalQuestion
        }
        try #require(draft.selection(in: workspace) == pair)
        draft.setSubagents(true, in: workspace)
        draft.updateComparisonDraft(original, id: oldID, in: workspace)
        let fresh = try #require(draft.comparisonDraft)
        #expect(draft.sharingID != oldID && fresh.choices.allSatisfy { $0 == nil })
        await draft.prepare(in: workspace)
        await draft.confirm(oldReview, in: workspace)
        #expect(draft.review == nil && peer.subagentInputs == [oldReview.proposal])
        #expect(peer.subagentReceipts.isEmpty && peer.state.research?.isEmpty == true)
        try peer.verifyWithheldSupplement()
    }

    @Test func withheldSupplementIgnoresPreviewAfterClosingAndReopening() async throws {
        let peer = try ResearchPeer()
        let draft = peer.draft, workspace = peer.workspace
        defer { workspace.home.disconnect() }
        var choice = try await peer.beginWithheldSupplement()
        choice.withholdAll()
        draft.updateComparisonDraft(choice, id: draft.sharingID, in: workspace)
        peer.pausePreview = true
        let preview = Task { await draft.prepare(in: workspace) }
        try await peer.waitFor { peer.delayedPreview != nil }
        draft.close()
        draft.show(in: workspace)
        peer.delayedPreview?.resume()
        await preview.value
        #expect(draft.review == nil && draft.comparisonDraft == nil && !draft.canPrepare(in: workspace))
        #expect(peer.subagentInputs.count == 1 && peer.subagentReceipts.isEmpty)
        try peer.verifyWithheldSupplement()
    }
}
#endif

#if DEBUG
extension HomeResearchClientTests {
    @Test(arguments: [false, true])
    func mixedVisibilityFollowsReselectedOriginalsOnlyAfterFreshApproval(_ separate: Bool) async throws {
        let peer = try ResearchPeer()
        let draft = peer.draft, workspace = peer.workspace
        defer { workspace.home.disconnect() }
        peer.enableComparison()
        peer.state.researchSubagentVersion = ComparisonDelivery.reviewVersion
        peer.state.researchSeparateChecks = true
        try await peer.start()
        try await peer.choosePair()
        let pair = draft.selection(in: workspace)
        try #require(pair.count == 2)
        let shared = "Compare heights in centimetres for survey Ash61."
        let pier = "Check the pier against the Cafe\u{301} gauge P37."
        let port = "Use the harbor datum at gate H84."
        let local = "Notebook Juniper906 is in the east locker."
        let parts = [shared, pier, port, local]
        let original = "  " + parts.joined(separator: "\n\n") + "  "
        draft.question = original
        draft.setSubagents(true, in: workspace)
        let firstID = draft.sharingID
        var first = try #require(draft.comparisonDraft)
        try #require(first.slots == parts && first.choices.allSatisfy { $0 == nil })
        first.choices = [.checksAndMain, .firstAndMain, .secondAndMain, .withheld]
        first.separateChecks = !separate
        draft.updateComparisonDraft(first, id: firstID, in: workspace)
        await draft.prepare(in: workspace)
        let old = try #require(draft.review)
        #expect(old.materials == pair && old.proposal.delivery == first.delivery)
        #expect(old.proposal.delivery?.question(for: .first) == "Check S1 independently.\n" + shared + "\n" + pier)
        #expect(old.proposal.delivery?.question(for: .second) == "Check S2 independently.\n" + shared + "\n" + port)
        #expect(first.partNumbers(for: .first) == [1, 2] && first.partNumbers(for: .second) == [1, 3])
        draft.edit(keepingSubagents: true)
        first.separateChecks = separate
        draft.updateComparisonDraft(first, id: firstID, in: workspace)
        #expect(draft.comparisonDraft == first && draft.selection(in: workspace) == pair)
        #expect(!draft.canConfirm(old, in: workspace) && draft.canPrepare(in: workspace))
        draft.setSubagents(false, in: workspace)
        #expect(draft.needsSharingChoice && !draft.canPrepare(in: workspace))
        await draft.prepare(in: workspace)
        draft.setSubagents(true, in: workspace)
        draft.updateComparisonDraft(first, id: firstID, in: workspace)
        let reopened = try #require(draft.comparisonDraft)
        #expect(draft.sharingID != firstID && reopened.choices.allSatisfy { $0 == nil })
        #expect(draft.question.utf8.elementsEqual(original.utf8) && !draft.canPrepare(in: workspace))
        await draft.prepare(in: workspace)

        // Keep the same physical owners of P37 and H84, but reverse their S1/S2 positions.
        draft.toggle(pair[0], in: workspace)
        draft.toggle(pair[0], in: workspace)
        let reversed = Array(pair.reversed())
        try #require(draft.selection(in: workspace) == reversed && !draft.canPrepare(in: workspace))
        draft.setSubagents(true, in: workspace)
        let nextID = draft.sharingID
        draft.updateComparisonDraft(first, id: nextID, in: workspace)
        var next = try #require(draft.comparisonDraft)
        try #require(next.originals == reversed.map(\.text) && next.slots == parts)
        #expect(next.choices.allSatisfy { $0 == nil })
        next.separateChecks = separate
        next.choices = [.checksAndMain, .secondAndMain, .firstAndMain, nil]
        draft.updateComparisonDraft(next, id: nextID, in: workspace)
        #expect(!draft.canPrepare(in: workspace) && next.partNumbers(for: .answer).isEmpty)
        await draft.prepare(in: workspace)
        await draft.confirm(old, in: workspace)
        #expect(peer.subagentInputs == [old.proposal] && peer.subagentReceipts.isEmpty)
        next.choices[3] = .withheld
        draft.updateComparisonDraft(next, id: nextID, in: workspace)
        let visible = try #require(draft.comparisonDraft)
        try #require(draft.canPrepare(in: workspace) && visible == next)
        #expect(visible.partNumbers(for: .planning).isEmpty && visible.partNumbers(for: nil) == [4])
        #expect(visible.partNumbers(for: .first) == [1, 3] && visible.partNumbers(for: .second) == [1, 2])
        #expect(visible.partNumbers(for: .answer) == [1, 2, 3])
        #expect(visible.reviewedSummary.contains("3") && visible.reviewedSummary.contains("1"))
        #expect(peer.subagentInputs == [old.proposal] && peer.subagentReceipts.isEmpty)

        // The synthetic subagent endpoint returns the first two fixture rows in order.
        peer.materials.swapAt(0, 1)
        await draft.prepare(in: workspace)
        let review = try #require(draft.review)
        let input = review.proposal
        let delivery = try #require(input.delivery)
        let cost = try #require(input.comparisonCost)
        #expect(input.requestID != old.proposal.requestID && input.question == old.proposal.question)
        #expect(input.sources == reversed.map(\.source) && review.materials == reversed)
        #expect(input.subagents == .v2 && delivery == visible.delivery && delivery.separateChecks == separate)
        #expect(separate ? cost.contains("3") : (cost.contains("2") && cost.contains("4")))
        #expect(delivery.originals.isEmpty && delivery.conditions.map(\.text) == [shared, pier, port])
        #expect(delivery.isValid(question: input.question, originals: reversed.map(\.text), mode: .home))
        #expect(!delivery.isValid(question: input.question, originals: pair.map(\.text), mode: .home))
        let planner = delivery.question(for: .planning)
        for text in parts + pair.map(\.text) { #expect(!planner.contains(text)) }
        let s1 = "Check S1 independently.\n" + shared + "\n" + port
        let s2 = "Check S2 independently.\n" + shared + "\n" + pier
        let main = "Compare S1 and S2 against the approved requirements.\n" + [shared, pier, port].joined(separator: "\n")
        #expect(delivery.question(for: .first).utf8.elementsEqual(s1.utf8))
        #expect(delivery.question(for: .second).utf8.elementsEqual(s2.utf8))
        #expect(delivery.question(for: .answer).utf8.elementsEqual(main.utf8) && input.question.utf8.elementsEqual(main.utf8))
        await draft.confirm(old, in: workspace)
        #expect(peer.subagentReceipts.isEmpty && peer.state.research?.isEmpty == true)
        try #require(draft.canConfirm(review, in: workspace) && draft.question.utf8.elementsEqual(original.utf8))

        peer.status = .completed
        peer.reportedRequests = separate ? 3 : 4
        await draft.confirm(review, in: workspace)
        await draft.confirm(review, in: workspace)
        let summary = try #require(draft.selected(in: workspace))
        #expect(summary.status == .completed && !summary.canCancel && summary.requestsSent == peer.reportedRequests)
        #expect(summary.reference.requestID == input.requestID && draft.pending == nil && draft.failure == nil)
        #expect(workspace.state.chats.first?.messages.last?.text == main && peer.reportSources == reversed)
        await draft.loadDetail(in: workspace)
        let report = try #require(draft.report(in: workspace))
        #expect(report.question == main && report.materials == reversed && report.summary == summary)
        #expect(peer.searches.count == 1 && peer.reads == [summary.reference])
        #expect(peer.previews.isEmpty && peer.confirmations.isEmpty && peer.comparisonInputs.isEmpty && peer.comparisonReceipts.isEmpty)
        #expect(peer.subagentInputs == [old.proposal, input] && peer.subagentReceipts == [review])
        let encoder = AppJSON.encoder()
        let exposed = try [encoder.encode(peer.searches), encoder.encode(peer.subagentInputs), encoder.encode(peer.subagentReceipts),
                           encoder.encode(workspace.state), encoder.encode(peer.state), encoder.encode(report)]
        for bytes in exposed {
            #expect(!String(decoding: bytes, as: UTF8.self).contains("Juniper906"))
        }
        draft.navigate(.compose)
        #expect(draft.question.utf8.elementsEqual(original.utf8) && peer.selectedRecord == "Private Home note D7")
        #expect(draft.needsSharingChoice && !draft.canPrepare(in: workspace))
    }
}
#endif

#if DEBUG
private extension ResearchPeer {
    var repeatedCondition: String { "Use the AlderBay672 survey datum at noon." }
    var copyQuestion: String {
        [question, repeatedCondition, repeatedCondition, "The notebook is in locker Tern984."].joined(separator: "\n")
    }

    func beginCopyReview() async throws -> ComparisonDraft {
        enableComparison()
        state.researchSubagentVersion = ComparisonDelivery.reviewVersion
        state.researchSeparateChecks = true
        try await start()
        try await choosePair()
        draft.question = copyQuestion
        draft.setSubagents(true, in: workspace)
        var scope = try #require(draft.comparisonDraft)
        try #require(scope.slots.count == 4)
        scope.choices = [.checksAndMain, .firstAndMain, .withheld, .withheld]
        scope.separateChecks = true
        draft.updateComparisonDraft(scope, id: draft.sharingID, in: workspace)
        try #require(scope.requiresCopyReview && !scope.copiesApproved && scope.delivery == nil)
        #expect(!draft.canPrepare(in: workspace))
        await draft.prepare(in: workspace)
        #expect(draft.review == nil && subagentInputs.isEmpty && subagentReceipts.isEmpty)
        #expect(previews.isEmpty && comparisonInputs.isEmpty && state.research?.isEmpty == true)
        let encoder = AppJSON.encoder()
        let beforeApproval = try [encoder.encode(searches), encoder.encode(state), encoder.encode(workspace.state)]
        for bytes in beforeApproval {
            let text = String(decoding: bytes, as: UTF8.self)
            #expect(!text.contains("AlderBay672") && !text.contains("Tern984"))
        }
        scope.setCopiesApproved(true)
        draft.updateComparisonDraft(scope, id: draft.sharingID, in: workspace)
        try #require(scope.copiesApproved && draft.canPrepare(in: workspace))
        #expect(subagentInputs.isEmpty && draft.review == nil)
        return scope
    }

    func verifyCopyBoundary() throws {
        #expect(draft.question.utf8.elementsEqual(copyQuestion.utf8))
        #expect(previews.isEmpty && confirmations.isEmpty && comparisonInputs.isEmpty && comparisonReceipts.isEmpty)
        let encoder = AppJSON.encoder()
        let exposed = try [encoder.encode(searches), encoder.encode(subagentInputs), encoder.encode(subagentReceipts),
                           encoder.encode(state), encoder.encode(workspace.state)]
        for bytes in exposed { #expect(!String(decoding: bytes, as: UTF8.self).contains("Tern984")) }
        for input in subagentInputs {
            let delivery = try #require(input.delivery)
            #expect(input.subagents == .v2 && delivery.conditions.map(\.text) == [question, repeatedCondition])
            #expect(input.question.components(separatedBy: repeatedCondition).count == 2)
            #expect(!delivery.question(for: .planning).contains(repeatedCondition))
        }
    }
}

extension HomeResearchClientTests {
    @Test(arguments: ["recipient", "method", "reselect", "disable", "withdraw"])
    func homeCopyReviewNeedsFreshApprovalEvenWithIdenticalMainText(_ change: String) async throws {
        let peer = try ResearchPeer()
        let draft = peer.draft, workspace = peer.workspace
        defer { workspace.home.disconnect() }
        let approved = try await peer.beginCopyReview()
        let pair = draft.selection(in: workspace)
        let oldID = draft.sharingID
        await draft.prepare(in: workspace)
        let old = try #require(draft.review)
        try #require(pair.count == 2 && draft.canConfirm(old, in: workspace))
        #expect(old.proposal.delivery?.question(for: .first).contains(peer.repeatedCondition) == true)
        #expect(old.proposal.delivery?.question(for: .second).contains(peer.repeatedCondition) == false)
        draft.edit(keepingSubagents: true)
        var changed = approved
        switch change {
        case "recipient": changed.choices[1] = .secondAndMain
        case "method": changed.separateChecks = false
        case "withdraw": changed.setCopiesApproved(false)
        default:
            if change == "disable" {
                draft.setSubagents(false, in: workspace)
            } else {
                // Re-select the very same message in the same position.
                draft.toggle(pair[1], in: workspace)
                draft.toggle(pair[1], in: workspace)
            }
            #expect(draft.needsSharingChoice && !draft.canPrepare(in: workspace))
            await draft.prepare(in: workspace)
            draft.setSubagents(true, in: workspace)
            draft.updateComparisonDraft(approved, id: oldID, in: workspace)
            changed = try #require(draft.comparisonDraft)
            #expect(draft.sharingID != oldID && changed.choices.allSatisfy { $0 == nil })
            changed.choices = approved.choices
            changed.separateChecks = approved.separateChecks
        }
        draft.updateComparisonDraft(changed, id: draft.sharingID, in: workspace)
        var fresh = try #require(draft.comparisonDraft)
        try #require(fresh.requiresCopyReview && !fresh.copiesApproved && fresh.delivery == nil)
        #expect(draft.selection(in: workspace) == pair && !draft.canPrepare(in: workspace))
        await draft.prepare(in: workspace)
        await draft.confirm(old, in: workspace)
        #expect(draft.review == nil && peer.subagentInputs == [old.proposal] && peer.subagentReceipts.isEmpty)
        fresh.setCopiesApproved(true)
        draft.updateComparisonDraft(fresh, id: draft.sharingID, in: workspace)
        await draft.prepare(in: workspace)
        let review = try #require(draft.review)
        let delivery = try #require(review.proposal.delivery)
        #expect(review.proposal.requestID != old.proposal.requestID && review.proposal.question == old.proposal.question)
        #expect(review.materials == pair && delivery.separateChecks == (change != "method"))
        #expect(delivery.question(for: .first).contains(peer.repeatedCondition) == (change != "recipient"))
        #expect(delivery.question(for: .second).contains(peer.repeatedCondition) == (change == "recipient"))
        await draft.confirm(old, in: workspace)
        try #require(peer.subagentReceipts.isEmpty && draft.canConfirm(review, in: workspace))
        peer.reportedRequests = delivery.separateChecks ? 3 : 4
        await draft.confirm(review, in: workspace)
        #expect(peer.subagentInputs == [old.proposal, review.proposal] && peer.subagentReceipts == [review])
        #expect(draft.selected(in: workspace)?.reference.requestID == review.proposal.requestID)
        try peer.verifyCopyBoundary()
    }

    @Test(arguments: ["oldPreview", "oldConfirm", "lost", "missingConsent"])
    func homeCopyReviewCannotDowngradeOrRepeatAnUncertainSubmission(_ outcome: String) async throws {
        let peer = try ResearchPeer()
        let draft = peer.draft, workspace = peer.workspace
        defer { workspace.home.disconnect() }
        let approved = try await peer.beginCopyReview()
        let id = draft.sharingID
        if outcome == "oldPreview" { peer.previewIssue = .response(status: 405, message: "Unsupported") }
        await draft.prepare(in: workspace)
        if outcome == "oldPreview" {
            try #require(draft.review == nil && draft.needsCheckChoice)
            peer.previewIssue = nil
            draft.chooseChecks(separately: false, in: workspace)
            draft.updateComparisonDraft(approved, id: id, in: workspace)
            let switched = try #require(draft.comparisonDraft)
            #expect(!switched.separateChecks && switched.choices == approved.choices && !switched.copiesApproved)
            #expect(peer.subagentReceipts.isEmpty && peer.state.research?.isEmpty == true)
        } else {
            let review = try #require(draft.review)
            peer.reject = outcome == "oldConfirm"
            peer.lostResponse = outcome == "lost"
            peer.stripReceipt = outcome == "missingConsent"
            peer.reportedRequests = 3
            await draft.confirm(review, in: workspace)
            await draft.confirm(review, in: workspace)
            await draft.check(in: workspace)
            #expect(peer.subagentReceipts == [review])
            switch outcome {
            case "oldConfirm":
                #expect(draft.pending == nil && draft.needsSharingChoice && draft.failure != nil)
                #expect(peer.state.research?.isEmpty == true)
            case "lost":
                #expect(draft.pending == nil && draft.selected(in: workspace)?.reference.requestID == review.proposal.requestID)
                draft.navigate(.compose)
            default:
                #expect(draft.pending == review.proposal.requestID && draft.submittedQuestion == review.proposal.question)
            }
        }
        #expect(!draft.canPrepare(in: workspace))
        await draft.prepare(in: workspace)
        #expect(peer.subagentInputs.count == 1 && draft.review == nil)
        try peer.verifyCopyBoundary()
    }
}
#endif
