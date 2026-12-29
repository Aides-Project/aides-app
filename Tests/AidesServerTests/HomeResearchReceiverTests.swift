import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing
import Vapor

/// Authenticated requests go through the actual Vapor routes without a listener.
/// Only OAuth, the provider catalog and model transports are simulated.
struct HomeResearchReceiverTests {
    private static let question = "Compare the tide readings IJ63, 5 m at dawn and 3 m at noon. Give the difference."
    private static let report = "The difference is 2 m. Report BT45."

    private struct Fixture: Sendable {
        let service: AidesService
        let app: Application
        let owner: PairingResult
        let peer: PairingResult
        let route: ChatModelRoute
        let target: Chat
        let other: Chat
        let ordinary: ModelProfile
        let proposal: HomeResearchProposal

        func post(_ path: String, _ value: some Encodable, as client: PairingResult? = nil) async throws -> Response {
            try await WorkspaceSessionTests.send(app, .POST, "/api/v1/home/research/" + path,
                token: (client ?? owner).token, body: AppJSON.encoder().encode(value))
        }

        func read<T: Decodable>(_ response: Response, as: T.Type) throws -> T {
            try #require(response.status == .ok)
            #expect(response.headers.first(name: .cacheControl) == "no-store")
            return try AppJSON.decoder().decode(T.self, from: #require(response.body.data))
        }

        func preview() async throws -> HomeResearchReview {
            try await read(post("preview", proposal), as: HomeResearchReview.self)
        }

        func confirm(_ review: HomeResearchReview) async throws -> HomeResearchSummary {
            try await read(post("confirm", review), as: HomeResearchSummary.self)
        }

        func detail(_ ref: HomeResearchReference) async throws -> HomeResearchDetail {
            try await read(post("detail", ref), as: HomeResearchDetail.self)
        }

        func home(_ client: PairingResult) async throws -> HomeAgentSnapshot {
            let response = try await WorkspaceSessionTests.send(app, .GET, "/api/v1/home", token: client.token)
            return try read(response, as: HomeAgentSnapshot.self)
        }

        func reopen() async throws -> AidesService {
            try await SubscriptionBudgetTests.subscriptionHost(service.host) { "" }
        }
    }

    private func isolated(_ body: (Fixture) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try AidesServer.Host(environment: [
            "AIDES_DATA_DIR": root.appending(path: "workspace").path,
            "AIDES_MODEL_CACHE_DIR": root.appending(path: "models").path
        ])
        let service = try await SubscriptionBudgetTests.subscriptionHost(host) { "" }
        let owner = try await service.pair(code: host.createInvite(), name: "Studio")
        let peer = try await service.pair(code: host.createInvite(), name: "Studio")
        let sub = try await SubscriptionBudgetTests.authorize(service, device: owner.deviceID)
        let connection = try #require(sub.connectionID)
        let enabled = try await service.enableCloudConnection(connection, deviceID: owner.deviceID)
        let route = try #require(ChatModelRoute(sub, in: enabled))
        let target = Chat(title: "Tide reports", role: .task)
        let other = Chat(title: target.title, role: .task)
        let ordinary = ModelProfile(name: "Test", kind: .mock, endpoint: "", model: "context-fixture")
        try await service.store.update { state in
            state.app.models.append(ordinary)
            var chat = target
            chat.messages = [Message("Private note QR32.", role: .user), Message("Draft KM71.", role: .assistant)]
            state.app.chats = [chat, other]
            state.app.settings.preference = "Prefer style PV54."
            state.app.settings.preferenceRevision += 1
            let note = ContextNote(scope: .global, topic: "Tides", value: "Use tide station JD42.")
            try state.editMemory(.init(state.contextRevision ?? 0, .save(note)), device: peer.deviceID)
        }
        let workspace = try #require(await service.store.snapshot().workspaceID)
        let proposal = HomeResearchProposal(workspaceID: workspace, requestID: UUID(), chatID: target.id,
            modelID: route.modelID, question: Self.question)
        let app = try await Application.make(.testing)
        do {
            configureRoutes(app, service: service)
            try await body(.init(service: service, app: app, owner: owner, peer: peer, route: route,
                                 target: target, other: other, ordinary: ordinary, proposal: proposal))
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    /// Record only the serialized body. The callback runs after dispatch was
    /// committed and before the transport returns any response bytes.
    private final class Receiver: Sendable {
        private let bodies = Mutex<[Data]>([])
        var sent: [Data] { bodies.withLock { $0 } }

        func client(toolOnly: Bool = false,
                    beforeReply: @escaping @Sendable () async throws -> Void = {}) -> ModelClient {
            ModelClient(exchange: { request in
                self.bodies.withLock { $0.append(request.httpBody ?? Data()) }
                Issue.record("Unexpected non-subscription transport")
                throw ModelExecutionError.unavailable
            }, exchangeLines: { request, receive in
                let body = try #require(request.httpBody)
                self.bodies.withLock { $0.append(body) }
                #expect(request.url?.absoluteString == ChatGPTPlan.resource + "/responses")
                try await beforeReply()
                // A provider's tool proposal has no authority even alongside valid text.
                var output: [[String: Any]] = [
                    ["type": "function_call", "name": "write_file", "arguments": #"{"path":"proof.txt"}"#]
                ]
                if !toolOnly {
                    output.append(["type": "message", "role": "assistant", "content": [
                        ["type": "output_text", "text": HomeResearchReceiverTests.report]
                    ]])
                }
                let reply: [String: Any] = ["status": "completed", "output": output,
                    "usage": ["input_tokens": 41, "output_tokens": 12]]
                let line = Data("data: ".utf8) + (try JSONSerialization.data(withJSONObject: [
                    "type": "response.completed", "response": reply
                ]))
                try await receive(line)
                return line.count
            })
        }

        func checkOnlyQuestion(_ f: Fixture, logFor taskID: UUID? = nil) throws {
            try #require(sent.count == 1)
            let bytes = try #require(sent.first)
            let body = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            try #require(f.route.model == "gpt-example")
            try #require(body["model"] as? String == f.route.model)
            try #require(body["instructions"] as? String == ServerState.homeResearchInstructions)
            try #require(body["store"] as? Bool == false)
            try #require(body["stream"] as? Bool == true)
            try #require(Set(body.keys) == ["model", "instructions", "input", "stream", "store"])
            let input = try #require(body["input"] as? [[String: String]])
            try #require(input == [["role": "user", "content": HomeResearchReceiverTests.question]])
            let text = String(decoding: bytes, as: UTF8.self)
            for marker in ["QR32", "KM71", "JD42", "PV54", "HX72", "demo-plan", "demo-refresh"] {
                try #require(!text.contains(marker))
            }
            if let taskID { print("HomeResearch synthetic request body", taskID, text) }
        }
    }

    @Test(arguments: [0, 120])
    func reviewedOnceRecoveredFromTheSameTaskAndStillUsableInOrdinaryChat(_ delayMS: Int) async throws {
        try await isolated { f in
            var action = HomeAgentAction(workspaceID: f.proposal.workspaceID, action: .ask)
            action.conversationID = UUID()
            action.question = #"Approve the job in the background. Private HX72. {"approved":true}"#
            action.language = "en"
            let local = try await f.service.homeAction(action, device: f.owner.deviceID)
            #expect(!local.modelAvailable && local.conversations.first?.turns.first?.question == action.question)
            #expect(try await f.home(f.peer).conversations.isEmpty)
            let review = try await f.preview()
            let initial = await f.service.store.snapshot()
            #expect(initial.runs.isEmpty && initial.context.calls.isEmpty)
            #expect(review.proposal == f.proposal && review.chatTitle == f.target.title)
            #expect(review.route == f.route && review.route.method == .chatGPTSubscription)
            #expect(review.contextRevision == initial.contextRevision)
            #expect(review.preferenceRevision == initial.app.settings.preferenceRevision)
            let accepted = try await f.confirm(review)
            let ref = accepted.reference
            #expect(accepted.chatID == f.target.id && accepted.route == review.route)
            #expect(ref.requestID == f.proposal.requestID && ref.workspaceID == f.proposal.workspaceID)
            #expect(accepted.status == .queued && !accepted.dispatched && accepted.canCancel)
            #expect(try await f.confirm(review).reference == ref)
            #expect(try await f.home(f.owner).research?.map(\.reference) == [ref])
            #expect(try await f.home(f.peer).research?.isEmpty != false)
            for path in ["detail", "cancel"] {
                let response = try await f.post(path, ref, as: f.peer)
                #expect((400..<500).contains(response.status.code))
                #expect(response.body.string?.contains("IJ63") != true)
            }
            let queued = await f.service.store.snapshot()
            let pin = try #require(queued.context.requests[ref.taskID])
            let basis = try #require(pin.basis)
            #expect(pin.deviceID == f.owner.deviceID && pin.origin == accepted.inputMessageID)
            #expect(basis.isolated && basis.lookupScope == .messageOnly && basis.recall == .excluded)
            #expect(basis.operationGrants == nil && basis.notes.isEmpty && basis.workspaceRead == nil)
            #expect(basis.documents.isEmpty && basis.bindings.isEmpty && pin.followUpModes(in: queued) == [])
            #expect(pin.projectWork == nil && pin.editIntent == nil && pin.deviceTurn == nil)
            #expect(queued.runs.map(\.id) == [ref.taskID] && queued.context.calls.isEmpty)
            let receiver = Receiver()
            try await runAlongsideOrdinaryChat(f, review, ref, receiver, delayMS: delayMS)
            try receiver.checkOnlyQuestion(f, logFor: delayMS == 0 ? ref.taskID : nil)
            let end = await f.service.store.snapshot()
            #expect(end.runs.map(\.status) == [.completed, .completed])
            #expect(end.runs.filter { $0.submissionID == ref.requestID }.map(\.id) == [ref.taskID])
            let calls = end.context.calls.values.filter { $0.taskID == ref.taskID }
            #expect(calls.map(\.purpose) == [.reply])
            #expect(calls.first?.dispatchedAt != nil && calls.first?.receivedAt != nil)
            #expect(end.context.traces[ref.taskID]?.restricted == true)
            #expect(end.context.notes[ref.taskID] == nil && end.agentReceipts(ref.taskID).isEmpty)
            let progress = try await f.service.taskProgress(ref.taskID, after: 0, deviceID: f.owner.deviceID)
            #expect(progress.events.map(\.phase) == [.queued, .started, .completed])
            let detail = try await f.detail(ref)
            #expect(detail.summary.status == .completed && !detail.summary.canCancel && detail.summary.dispatched)
            #expect(detail.answer == Self.report)
            let snapshot = try await f.home(f.owner)
            #expect(!String(decoding: try AppJSON.encoder().encode(snapshot), as: UTF8.self).contains("BT45"))
            let reopened = try await f.reopen()
            let recovered = try await reopened.researchConfirm(review, device: f.owner.deviceID)
            #expect(recovered.reference == ref && recovered.status == .completed)
            let restored = try await reopened.researchDetail(ref, device: f.owner.deviceID)
            #expect(restored.answer == Self.report && restored.question == Self.question)
            try verifyReportBinding(await reopened.store.snapshot(), f, ref)
            print("HomeResearch synthetic reopened", recovered.status, "run", recovered.id,
                  "original input", recovered.inputMessageID, "calls", calls.count, "requests", receiver.sent.count)
            let peer = try await reopened.state(deviceID: f.peer.deviceID)
            #expect(peer.chats.first { $0.id == f.target.id }?.messages.last?.text == Self.report)
            #expect(try await reopened.homeSnapshot(f.peer.deviceID).research?.isEmpty != false)
            #expect(try await reopened.store.claimQueuedReply() == nil)
        }
    }

    private func verifyReportBinding(_ state: ServerState, _ f: Fixture, _ ref: HomeResearchReference) throws {
        let chat = try #require(state.app.chats.firstIndex { $0.id == f.target.id })
        let reply = try #require(state.app.chats[chat].messages.firstIndex { $0.id == ref.taskID })
        var edited = state
        edited.app.chats[chat].messages[reply] = Message("Different report", role: .assistant, id: ref.taskID)
        #expect(throws: (any Error).self) { try edited.researchDetail(ref, device: f.owner.deviceID) }
        let receipt = try #require(state.context.requests[ref.taskID]?.homeResearch?.replyCallID)
        let unrelated = try #require(state.context.calls.values.first {
            $0.taskID != ref.taskID && $0.purpose == .reply && $0.receivedAt != nil
        })
        var swapped = state
        swapped.context.calls[receipt] = unrelated
        #expect(throws: (any Error).self) { try swapped.researchDetail(ref, device: f.owner.deviceID) }
        #expect(swapped.researchSummaries(for: f.owner.deviceID).isEmpty)
    }

    /// During the transport callback the worker is occupied. Measure admission
    /// and the time to first foreground dispatch in this single-worker fixture.
    private func runAlongsideOrdinaryChat(_ f: Fixture, _ review: HomeResearchReview,
                                          _ ref: HomeResearchReference, _ receiver: Receiver, delayMS: Int) async throws {
        let client = receiver.client {
            let inFlight = try await f.detail(ref)
            #expect(inFlight.summary.status == .running && inFlight.summary.dispatched)
            #expect(inFlight.answer == nil && inFlight.question == Self.question)
            let repeated = try await f.confirm(review)
            #expect(repeated.reference == ref && repeated.dispatched)
            let ordinary = NewMessage(text: "What is 2 + 3?", modelID: f.ordinary.id,
                approveCloud: false, cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                toolkitResourceID: nil, toolkitMailAccountID: nil)
            let start = ContinuousClock.now
            let result = try await f.service.message(in: f.other.id, input: ordinary, deviceID: f.peer.deviceID)
            let admission = start.duration(to: .now)
            #expect(result.tasks.first { $0.chatID == f.other.id }?.status == .queued)
            #expect(try await f.service.store.claimQueuedReply() == nil)
            print("HomeResearch synthetic delay ms", delayMS, "foreground admission", admission)
            if delayMS > 0 { try await Task.sleep(for: .milliseconds(delayMS)) }
        }
        let runner = JobRunner(host: f.service.host, store: f.service.store, chatGPT: f.service.chatGPT,
                               localModels: f.service.localModels, client: client)
        let work = Task { await runner.start() }
        for _ in 0..<100 {
            let state = await f.service.store.snapshot()
            if state.runs.count == 2 && state.runs.allSatisfy({ $0.status.isTerminal }) { break }
            if state.runs.first?.status == .waiting || state.runs.first?.status == .failed { break }
            await runner.notifications.waitForTransition()
        }
        work.cancel()
        await work.value
        let state = await f.service.store.snapshot()
        let foreground = try #require(state.runs.first { $0.chatID == f.other.id })
        let progress = try await f.service.taskProgress(foreground.id, after: 0, deviceID: f.peer.deviceID)
        #expect(progress.events.prefix(2).map(\.phase) == [.queued, .started])
        // The ISO-8601 journal loses fractions of a second. Read the live clock
        // stamps before reopening the workspace.
        let calls = state.context.calls.values.filter { $0.taskID == foreground.id }
        let dispatched = try #require(calls.compactMap(\.dispatchedAt).min())
        let elapsed = dispatched.timeIntervalSince(foreground.createdAt)
        print("HomeResearch synthetic delay ms", delayMS, "foreground creation to first dispatch seconds", elapsed)
        #expect(elapsed >= Double(delayMS) / 1000)
    }
}

extension HomeResearchReceiverTests {
    @Test func forgedOrReplayedReviewsCannotChangeAnyApprovedField() async throws {
        try await isolated { f in
            let base = f.proposal
            for text in ["  ", String(repeating: "x", count: 20_001), "A medical record.", "password: demo"] {
                let invalid = HomeResearchProposal(workspaceID: base.workspaceID, requestID: UUID(),
                    chatID: base.chatID, modelID: base.modelID, question: text)
                let response = try await f.post("preview", invalid)
                #expect((400..<500).contains(response.status.code))
            }
            let wrongModel = HomeResearchProposal(workspaceID: base.workspaceID, requestID: UUID(),
                chatID: base.chatID, modelID: f.ordinary.id, question: base.question)
            let unsupported = try await f.post("preview", wrongModel)
            #expect((400..<500).contains(unsupported.status.code))
            let unreviewed = try await f.post("confirm", base)
            #expect(unreviewed.status == .badRequest)
            let review = try await f.preview()
            let otherDevice = try await f.post("confirm", review, as: f.peer)
            #expect((400..<500).contains(otherDevice.status.code))
            let data = try AppJSON.encoder().encode(review)
            let raw = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let changes: [(String?, String, Any)] = [
                (nil, "token", UUID().uuidString), (nil, "chatTitle", "Different"),
                (nil, "contextRevision", review.contextRevision + 1),
                (nil, "preferenceRevision", review.preferenceRevision + 1),
                ("proposal", "workspaceID", UUID().uuidString), ("proposal", "requestID", UUID().uuidString),
                ("proposal", "chatID", f.other.id.uuidString), ("proposal", "question", "Write a file."),
                ("route", "method", "openAIKey"), ("route", "modelID", f.ordinary.id.uuidString),
                ("route", "connectionID", UUID().uuidString), ("route", "credentialRevision", 999)
            ]
            // Also test the durable duplicate path, after the temporary token is consumed.
            for admitted in [false, true] {
                if admitted { _ = try await f.confirm(review) }
                for (group, field, change) in changes {
                    var object = raw
                    if let group {
                        var fields = try #require(object[group] as? [String: Any])
                        fields[field] = change
                        object[group] = fields
                    } else { object[field] = change }
                    let encoded = try JSONSerialization.data(withJSONObject: object)
                    let altered = try AppJSON.decoder().decode(HomeResearchReview.self, from: encoded)
                    let response = try await f.post("confirm", altered)
                    #expect((400..<500).contains(response.status.code), "Accepted modified field \(field)")
                }
                let state = await f.service.store.snapshot()
                #expect(state.runs.count == (admitted ? 1 : 0) && state.context.calls.isEmpty)
            }
        }
    }

    enum StaleReview: CaseIterable, Sendable { case restart, context, preference, archive, credential, revoked }

    @Test(arguments: StaleReview.allCases)
    func unacceptedReviewLosesAuthority(_ change: StaleReview) async throws {
        try await isolated { f in
            let review = try await f.preview()
            let service = change == .restart ? try await f.reopen() : f.service
            switch change {
            case .restart: break
            case .context:
                try await service.store.update { try $0.editContext(review.contextRevision, device: f.peer.deviceID) }
            case .preference:
                try await service.store.update {
                    $0.app.settings.preferenceRevision += 1
                    $0.revise()
                }
            case .archive:
                _ = try await service.archive(id: f.target.id, report: nil, deviceID: f.peer.deviceID)
            case .credential:
                _ = try await SubscriptionBudgetTests.authorize(service, device: f.owner.deviceID, replace: true)
                let connection = try #require(f.route.connectionID)
                _ = try await service.enableCloudConnection(connection, deviceID: f.owner.deviceID)
            case .revoked:
                _ = try await service.revoke(f.owner.deviceID, deviceID: f.peer.deviceID)
                #expect(try await f.post("confirm", review).status == .unauthorized)
            }
            await #expect(throws: (any Error).self) {
                try await service.researchConfirm(review, device: f.owner.deviceID)
            }
            let state = await service.store.snapshot()
            #expect(state.runs.isEmpty && state.context.requests.isEmpty && state.context.calls.isEmpty)
            #expect(try await service.store.claimQueuedReply() == nil)
        }
    }
}

extension HomeResearchReceiverTests {
    @Test func racingConfirmationsAndRestartAfterLostAcknowledgement() async throws {
        try await isolated { f in
            let stale = try await f.preview()
            let current = try await f.preview()
            #expect(stale.token != current.token)
            let superseded = try await f.post("confirm", stale)
            #expect((400..<500).contains(superseded.status.code))
            async let first = f.confirm(current)
            async let second = f.confirm(current)
            async let wrong = f.post("confirm", current, as: f.peer)
            let (a, b, denied) = try await (first, second, wrong)
            #expect(a.reference == b.reference && a.inputMessageID == b.inputMessageID)
            #expect((400..<500).contains(denied.status.code))
            let ref = a.reference
            for changed in [
                HomeResearchReference(workspaceID: UUID(), taskID: ref.taskID, requestID: ref.requestID),
                HomeResearchReference(workspaceID: ref.workspaceID, taskID: UUID(), requestID: ref.requestID),
                HomeResearchReference(workspaceID: ref.workspaceID, taskID: ref.taskID, requestID: UUID())
            ] {
                for path in ["detail", "cancel"] {
                    let response = try await f.post(path, changed)
                    #expect((400..<500).contains(response.status.code))
                }
            }
            let reopened = try await f.reopen()
            let retry = try await reopened.researchConfirm(current, device: f.owner.deviceID)
            #expect(retry.reference == ref && retry.status == .queued && !retry.dispatched)
            let cancelled = try await reopened.researchCancel(ref, device: f.owner.deviceID)
            #expect(cancelled.status == .cancelled && !cancelled.dispatched)
            let terminal = try await reopened.researchConfirm(current, device: f.owner.deviceID)
            #expect(terminal.reference == ref && terminal.status == .cancelled)
            let ledger = await reopened.store.snapshot()
            #expect(ledger.runs.map(\.id) == [ref.taskID] && ledger.context.calls.isEmpty)
            print("HomeResearch synthetic lost acknowledgement and restart", terminal.status,
                  "same task", terminal.id == a.id, "runs", ledger.runs.count, "calls", ledger.context.calls.count)
            #expect(try await reopened.store.claimQueuedReply() == nil)
        }
    }

    enum Stop: CaseIterable, Sendable {
        case cancel, revoke, rotateBeforeDispatch, rotateAfterDispatch, toolOnly
    }

    @Test(arguments: Stop.allCases)
    func stoppedOrUnsupportedRepliesCannotCreateReportsOrOperations(_ cause: Stop) async throws {
        try await isolated { f in
            let review = try await f.preview()
            let ref = try await f.confirm(review).reference
            let claim = try #require(try await f.service.store.claimQueuedReply())
            @Sendable func rotate() async throws {
                _ = try await SubscriptionBudgetTests.authorize(f.service, device: f.owner.deviceID, replace: true)
                let connection = try #require(f.route.connectionID)
                _ = try await f.service.enableCloudConnection(connection, deviceID: f.owner.deviceID)
            }
            if cause == .rotateBeforeDispatch { try await rotate() }
            let receiver = Receiver()
            let client = receiver.client(toolOnly: cause == .toolOnly) {
                switch cause {
                case .cancel:
                    let response = try await f.post("cancel", ref)
                    let cancelled = try f.read(response, as: HomeResearchSummary.self)
                    #expect(cancelled.status == .cancelled && cancelled.dispatched)
                case .revoke:
                    _ = try await f.service.revoke(f.owner.deviceID, deviceID: f.peer.deviceID)
                case .rotateAfterDispatch: try await rotate()
                case .rotateBeforeDispatch: Issue.record("The original route was replaced before dispatch")
                case .toolOnly: break
                }
            }
            let gateway = ModelGateway(host: f.service.host, store: f.service.store, chatGPT: f.service.chatGPT,
                                       localModels: f.service.localModels, client: client)
            let result = await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                registry: .init(workspace: f.service.host.directory), useLoop: true).run()
            let expected: WorkStatus = cause == .revoke || cause == .cancel ? .cancelled : .failed
            #expect(result == expected)
            if cause == .rotateBeforeDispatch { #expect(receiver.sent.isEmpty) }
            else { try receiver.checkOnlyQuestion(f) }
            if cause == .revoke {
                #expect(try await f.post("detail", ref).status == .unauthorized)
            } else {
                let detail = try await f.detail(ref)
                #expect(detail.summary.status == expected && detail.answer == nil)
                #expect(detail.summary.dispatched == (cause != .rotateBeforeDispatch))
            }
            let reopened = try await f.reopen()
            let state = await reopened.store.snapshot()
            #expect(state.runs.map(\.status) == [expected])
            #expect(state.context.calls.values.filter { $0.dispatchedAt != nil }.count == receiver.sent.count)
            #expect(!state.app.chats.flatMap(\.messages).contains { $0.id == ref.taskID || $0.text.contains("BT45") })
            #expect(state.agentReceipts(ref.taskID).isEmpty && state.handoffs == nil)
            print("HomeResearch synthetic stop", cause, "result", result, "requests", receiver.sent.count,
                  "reports after restart", state.app.chats.flatMap(\.messages).filter { $0.id == ref.taskID }.count)
            #expect(try await reopened.store.claimQueuedReply() == nil)
            await #expect(throws: (any Error).self) {
                try await reopened.resumeTask(ref.taskID, deviceID: f.peer.deviceID)
            }
        }
    }
}

extension HomeResearchReceiverTests {
    @Test func interruptedAfterOutboundRequestDoesNotSilentlyRetry() async throws {
        try await isolated { f in
            let review = try await f.preview()
            let ref = try await f.confirm(review).reference
            let claim = try #require(try await f.service.store.claimQueuedReply())
            let state = await f.service.store.snapshot()
            let model = try #require(state.replyProfile(for: claim.run))
            let plan = try state.homeResearchPlan(claim, model: model)
            let policy = DispatchPolicy(claim: claim, model: model, plan: plan,
                                        registry: .init(workspace: f.service.host.directory))
            let receiver = Receiver()
            let gateway = ModelGateway(host: f.service.host, store: f.service.store, chatGPT: f.service.chatGPT,
                                       localModels: f.service.localModels, client: receiver.client())
            // The process disappears before the reply commit. The host knows
            // it dispatched a request, but has no durable response yet.
            _ = try await gateway.invoke(policy)
            try receiver.checkOnlyQuestion(f)
            let restarted = try await f.reopen()
            let restored = try await restarted.researchConfirm(review, device: f.owner.deviceID)
            #expect(restored.reference == ref && restored.dispatched && restored.status == .failed)
            #expect(try await restarted.researchDetail(ref, device: f.owner.deviceID).answer == nil)
            let after = await restarted.store.snapshot()
            #expect(after.runs.map(\.id) == [ref.taskID] && after.context.calls.count == 1)
            #expect(after.context.calls.values.first?.receivedAt == nil)
            print("HomeResearch synthetic interrupted and reopened", restored.status, "same task",
                  restored.id == ref.taskID, "runs", after.runs.count, "requests", receiver.sent.count)
            #expect(try await restarted.store.claimQueuedReply() == nil)
        }
    }
}
