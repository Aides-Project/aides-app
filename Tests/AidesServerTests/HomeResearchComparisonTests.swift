import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

struct HomeResearchComparisonTests {
    private static let quotes = [
        "Quote A: delivery June 6, installation time not confirmed.",
        "Quote B: delivery June 9, setup included."
    ]
    private static let question = "Which supplier can deliver before the June 8 opening? Identify what is missing."
    private static let report = "Quote A lists June 6 [S1]. Confirm installation first. Quote B arrives June 9 [S2]."

    // Keep all setup traffic separate from the comparison receiver. The real
    // subscription encoder and dispatch gate run before either callback.
    private final class Receiver: Sendable {
        private let bodies = Mutex<[Data]>([])
        var sent: [Data] { bodies.withLock { $0 } }

        func client(answer: String = HomeResearchComparisonTests.report, ordinarySeed: Bool = false,
                    beforeReply: @escaping @Sendable () async throws -> Void = {}) -> ModelClient {
            ModelClient(exchange: { _ in
                Issue.record("Unexpected non-subscription transport")
                throw ModelExecutionError.unavailable
            }, exchangeLines: { request, receive in
                let data = try #require(request.httpBody)
                self.bodies.withLock { $0.append(data) }
                try #require(request.httpMethod == "POST" && request.url?.absoluteString == ChatGPTPlan.resource + "/responses")
                let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
                let rules = try #require(body["instructions"] as? String)
                let planning = rules.contains(#"{"action":"answer"}"#)
                // Only ordinary source setup may offer a default directory.
                // Acknowledge the question without consulting that directory.
                try #require(ordinarySeed || !planning)
                if !planning { try await beforeReply() }
                let text = planning ? #"{"action":"answer"}"# : answer
                var bytes = 0
                for line in try HomeResearchReceiverTests.ProviderReply.text.events(answer: text) {
                    try await receive(line)
                    bytes += line.count
                }
                return bytes
            })
        }
    }

    private static func execute(_ service: AidesService, claim: ClaimedReply, client: ModelClient) async -> WorkStatus {
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
            localModels: service.localModels, client: client)
        return await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
            registry: .init(workspace: service.host.directory), useLoop: true).run()
    }

    // A completed ordinary reply does not necessarily grant later reuse.
    // Throw a typed refusal so the offline probe can identify that boundary
    // without registering an unexpected Swift Testing failure.
    enum SourceFailure: Error { case restricted }

    static func ordinarySource(_ text: String, service: AidesService, owner: UUID,
                                       modelID: UUID, messageOnly: Bool = false) async throws -> Run {
        let chat = UUID()
        let app = try await service.createChat(.init(title: "Supplier notes WM73", role: .task,
            projectID: nil, areaID: nil, id: chat), deviceID: owner)
        let model = try #require(app.models.first { $0.id == modelID })
        let route = try #require(ChatModelRoute(model, in: app))
        let current = await service.store.snapshot()
        var choice = TurnSelection(revision: try #require(current.contextRevision))
        choice.messageOnly = true
        choice.modelID = route.modelID
        choice.connectionID = route.connectionID
        choice.credentialRevision = route.credentialRevision
        choice.preferenceRevision = app.settings.preferenceRevision
        let input = NewMessage(text: text, modelID: model.id, approveCloud: !model.kind.isLocal, cloudPreferenceRevision: nil,
            computerObservation: nil, attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil,
            selection: messageOnly ? choice : nil, expectedRoute: route, requestID: UUID())
        _ = try await service.message(in: chat, input: input, deviceID: owner)
        let claim = try #require(try await service.store.claimQueuedReply())
        try #require(!claim.isHomeResearch && claim.chatID == chat)
        let receiver = Receiver()
        let result = await execute(service, claim: claim, client: receiver.client(answer: "Acknowledged TW83.", ordinarySeed: !messageOnly))
        try #require(result == .completed)
        if model.kind.isLocal {
            try #require(receiver.sent.isEmpty)
        } else {
            // Compare decoded user content, including quotes and line breaks.
            // An escaped JSON substring can miss those or match instructions.
            let sent = try receiver.sent.contains { data in
                guard let fields = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let input = fields["input"] as? [[String: Any]] else { return false }
                return input.contains { message in
                    guard message["role"] as? String == "user" else { return false }
                    if let value = message["content"] as? String { return value.utf8.elementsEqual(text.utf8) }
                    guard let blocks = message["content"] as? [[String: Any]] else { return false }
                    return blocks.contains { block in
                        block["type"] as? String == "input_text" &&
                            (block["text"] as? String)?.utf8.elementsEqual(text.utf8) == true
                    }
                }
            }
            try #require(sent)
        }
        let state = await service.store.snapshot()
        let run = try #require(state.runs.first { $0.id == claim.run.id })
        let trace = try #require(state.context.traces[run.id])
        try #require(run.status == .completed && trace.completedAtRevision != nil)
        if !messageOnly && !model.kind.isLocal {
            let calls = state.context.calls.values.filter { $0.taskID == run.id }
            #expect(calls.filter { $0.purpose == .reply }.count == 1)
            #expect(calls.filter { $0.purpose == .lookup }.count <= 1)
            #expect(trace.sources.isEmpty && state.agentReceipts(run.id).isEmpty)
            if trace.restricted { throw SourceFailure.restricted }
        }
        return run
    }

    /// The paired receiver can review the same genuine source records before
    /// starting its own worker. No search hit or trace is synthesized.
    static func approvedReview(service: AidesService, owner: UUID, destination: UUID,
                               modelID: UUID, question: String) async throws -> HomeResearchReview {
        var ids = [UUID]()
        for quote in quotes {
            let source = try await ordinarySource(quote, service: service, owner: owner, modelID: modelID)
            ids.append(source.inputMessageID)
        }
        let state = await service.store.snapshot()
        let workspace = try #require(state.workspaceID)
        let search = HomeResearchSourceRequest(workspaceID: workspace, chatID: destination,
            modelID: modelID, query: "Quote")
        let hits = try await service.researchSources(search, device: owner)
        let materials = try ids.map { id in try #require(hits.first { $0.source.id == id }) }
        try #require(materials.map(\.text) == quotes)
        let proposal = HomeResearchProposal(workspaceID: workspace, requestID: UUID(), chatID: destination,
            modelID: modelID, question: question, sources: materials.map(\.source))
        let review = try await service.researchPreview(proposal, device: owner)
        try #require(review.materials == materials)
        let after = await service.store.snapshot()
        try #require(after.context.calls.count == state.context.calls.count && after.runs.count == state.runs.count)
        return review
    }

    private struct Fixture: Sendable {
        let service: AidesService
        let owner: UUID
        let peer: UUID
        let review: HomeResearchReview
        let sources: [WorkspaceSource]

        var proposal: HomeResearchProposal { review.proposal }

        func selecting(_ sources: [WorkspaceSource]?, in chat: UUID? = nil) -> HomeResearchProposal {
            .init(workspaceID: proposal.workspaceID, requestID: proposal.requestID, chatID: chat ?? proposal.chatID,
                  modelID: proposal.modelID, question: proposal.question, sources: sources)
        }

        func search(_ query: String = "Quote", as device: UUID? = nil, in chat: UUID? = nil) async throws -> [HomeResearchMaterial] {
            let input = HomeResearchSourceRequest(workspaceID: proposal.workspaceID, chatID: chat ?? proposal.chatID,
                modelID: proposal.modelID, query: query)
            return try await service.researchSources(input, device: device ?? owner)
        }

        func reopen() async throws -> AidesService {
            try await SubscriptionBudgetTests.subscriptionHost(service.host, jobClient: Receiver().client()) { "" }
        }
    }

    private func isolated(_ body: (Fixture) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try AidesServer.Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path,
            "AIDES_MODEL_CACHE_DIR": root.appending(path: "models").path])
        let service = try await SubscriptionBudgetTests.subscriptionHost(host, jobClient: Receiver().client()) { "" }
        let owner = try await service.pair(code: host.createInvite(), name: "Studio").deviceID
        let peer = try await service.pair(code: host.createInvite(), name: "Studio").deviceID
        let model = try await SubscriptionBudgetTests.authorize(service, device: owner)
        _ = try await service.enableCloudConnection(#require(model.connectionID), deviceID: owner)
        let destination = UUID()
        _ = try await service.createChat(.init(title: "Exhibition PD90", role: .task, projectID: nil,
            areaID: nil, id: destination), deviceID: owner)
        let review = try await Self.approvedReview(service: service, owner: owner, destination: destination,
            modelID: model.id, question: Self.question)
        let sources = try #require(review.proposal.sources)
        try #require(sources.count == 2 && sources[0].id != sources[1].id && sources[0].chat != sources[1].chat)
        try await body(Fixture(service: service, owner: owner, peer: peer, review: review, sources: sources))
    }

    private static func edit(_ service: AidesService, _ change: MemoryChange, by device: UUID) async throws {
        try await service.store.update { state in
            try state.editMemory(.init(state.contextRevision ?? 0, change), device: device)
        }
    }

    /// Validate the received HTTP bytes, including the independently decoded
    /// reference blocks. Neither a prompt inspection nor the report is a receipt.
    private func checkWire(_ receiver: Receiver) throws {
        let bodies = receiver.sent
        try #require(bodies.count == 1)
        let data = try #require(bodies.first)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(body.keys) == ["model", "instructions", "input", "stream", "store"])
        #expect(body["model"] as? String == "gpt-example")
        #expect(body["stream"] as? Bool == true && body["store"] as? Bool == false)
        #expect(body["instructions"] as? String == ServerState.comparisonInstructions)
        #expect(ServerState.comparisonInstructions.contains(ComparisonGuidance.answer))
        let messages = try #require(body["input"] as? [[String: Any]])
        try #require(messages.count == 1 && messages[0]["role"] as? String == "user")
        #expect(Set(messages[0].keys) == ["role", "content"])
        let blocks = try #require(messages[0]["content"] as? [[String: String]])
        try #require(blocks.count == 3)
        let prefix = "Context data (use only for its stated purpose):\n"
        for (index, quote) in Self.quotes.enumerated() {
            let block = blocks[index]
            #expect(Set(block.keys) == ["type", "text"] && block["type"] == "input_text")
            let text = try #require(block["text"])
            try #require(text.hasPrefix(prefix))
            let object = try JSONSerialization.jsonObject(with: Data(text.dropFirst(prefix.count).utf8))
            let material = try #require(object as? [String: String])
            #expect(material == ["kind": "reference", "citation": "S\(index + 1)",
                                 "label": "Source \(index + 1)", "text": quote])
        }
        #expect(blocks[2] == ["type": "input_text", "text": Self.question])
        let serialized = String(decoding: data, as: UTF8.self)
        for marker in ["WM73", "TW83", "PD90", "demo-plan", "demo-refresh"] {
            #expect(!serialized.contains(marker))
        }
        print("Synthetic comparison request", data.count, "bytes", serialized)
    }

    @Test func reviewedPairSurvivesRestartAndOnlyItsTextsReachTheProvider() async throws {
        try await isolated { f in
            let id = try await f.service.researchConfirm(f.review, device: f.owner)
            let service = try await f.reopen()
            let replay = try await service.researchConfirm(f.review, device: f.owner)
            #expect(replay.reference == id.reference && replay.status == .queued)
            let claim = try #require(try await service.store.claimQueuedReply())
            try #require(claim.isHomeResearch && claim.run.id == id.id)
            let receiver = Receiver()
            let result = await Self.execute(service, claim: claim, client: receiver.client())
            try checkWire(receiver)
            try #require(result == .completed)
            let reopened = try await f.reopen()
            let detail = try await reopened.researchDetail(id.reference, device: f.owner)
            #expect(detail.answer == Self.report && detail.question == Self.question)
            #expect(detail.comparisonRecord == .direct)
            #expect(ServerState.comparisonInstructions.contains("Zero subtasks were authorized"))
            #expect(detail.materials == f.review.materials && detail.summary.dispatched)
            await #expect(throws: (any Error).self) {
                try await reopened.researchDetail(id.reference, device: f.peer)
            }
            let state = await reopened.store.snapshot()
            let trace = try #require(state.context.traces[id.id])
            #expect(trace.restricted && trace.approved && trace.sources.isEmpty && trace.completedAtRevision != nil)
            #expect(trace.localHistory == nil && trace.localMemory == nil && trace.localReplayRevision == nil)
            let request = try #require(state.context.requests[id.id])
            let auth = try WorkspaceSourceAuth(state)
            let frozen = try f.sources.map { try auth.issue($0.unsigned) }
            let epoch = try state.researchEpoch(f.sources)
            #expect(request.selection?.workspaceSources == frozen)
            #expect(request.homeResearch?.sourceEpoch == epoch)
            let calls = state.context.calls.values.filter { $0.taskID == id.id }
            #expect(calls.map(\.purpose) == [.reply] && calls.first?.receivedAt != nil)
            #expect(state.agentReceipts(id.id).isEmpty && state.handoffs == nil)
            let input = String(decoding: try AppJSON.encoder().encode(request), as: UTF8.self)
            for quote in Self.quotes { #expect(!input.contains(quote)) }
            for app in [state.chatState, state.chatState(for: UUID())] {
                let chat = try #require(app.chats.first { $0.id == id.chatID })
                #expect(chat.messages.first?.text == Self.question)
                #expect(chat.messages.last?.text == "The source is no longer available.")
                #expect(!String(decoding: try AppJSON.encoder().encode(app), as: UTF8.self).contains(Self.report))
            }
            for device in [f.owner, f.peer] {
                let shared = state.chatState(for: device)
                let chat = try #require(shared.chats.first { $0.id == id.chatID })
                #expect(chat.messages.map(\.text) == [Self.question, Self.report])
                let home = try await reopened.homeSnapshot(device)
                #expect((home.research ?? []).contains { $0.reference == id.reference } == (device == f.owner))
                let feed = String(decoding: try AppJSON.encoder().encode(home), as: UTF8.self)
                #expect(!feed.contains(Self.report) && !feed.contains("WM73"))
                for quote in Self.quotes { #expect(!feed.contains(quote)) }
            }
            #expect(try await reopened.researchConfirm(f.review, device: f.owner).reference == id.reference)
            #expect(try await reopened.store.claimQueuedReply() == nil)
            #expect(receiver.sent.count == 1)
        }
    }

    @Test func bothLocationsAndBodiesMustMatchTheReviewAndItsOwner() async throws {
        try await isolated { f in
            let before = await f.service.store.snapshot()
            let a = f.sources[0], b = f.sources[1]
            let auth = try WorkspaceSourceAuth(before)
            let ordinary = try auth.issue(a.unsigned)
            try before.validateWorkspaceSource(ordinary)
            #expect(throws: (any Error).self) { try before.validateWorkspaceSource(a) }
            var interval = a.unsigned
            interval.intervalOnly = true
            let range = try auth.issue(interval)
            try before.validateWorkspaceSource(range)
            let originalChat = try #require(a.chat)
            for proposal in [f.selecting([]), f.selecting([a]), f.selecting([a, a]), f.selecting([a.unsigned, b]),
                             f.selecting([ordinary, b]), f.selecting([range, b]),
                             f.selecting([a, b, a]), f.selecting([a, b], in: originalChat)] {
                await #expect(throws: (any Error).self) { try await f.service.researchPreview(proposal, device: f.owner) }
            }
            await #expect(throws: (any Error).self) { try await f.search(" \n ") }
            await #expect(throws: (any Error).self) { try await f.service.researchPreview(f.proposal, device: f.peer) }
            await #expect(throws: (any Error).self) { try await f.service.researchConfirm(f.review, device: f.peer) }
            let accepted = try #require(f.review.materials)
            func edited(_ proposal: HomeResearchProposal, _ bodies: [HomeResearchMaterial]?) -> HomeResearchReview {
                .init(proposal: proposal, token: f.review.token, chatTitle: f.review.chatTitle, route: f.review.route,
                      contextRevision: f.review.contextRevision, preferenceRevision: f.review.preferenceRevision,
                      materials: bodies)
            }
            let blank = HomeResearchMaterial(source: b, title: accepted[1].title, text: "")
            let altered = HomeResearchMaterial(source: b, title: accepted[1].title, text: accepted[0].text)
            for input in [edited(f.proposal, nil), edited(f.proposal, [accepted[0]]),
                          edited(f.proposal, [accepted[0], blank]), edited(f.proposal, [accepted[0], altered]),
                          edited(f.selecting([b, a]), Array(accepted.reversed())), edited(f.selecting(nil), nil)] {
                await #expect(throws: (any Error).self) { try await f.service.researchConfirm(input, device: f.owner) }
            }
            let after = await f.service.store.snapshot()
            #expect(after.runs.count == before.runs.count && after.context.calls.count == before.context.calls.count)
            #expect(after.app.chats.first { $0.id == f.proposal.chatID }?.messages.isEmpty == true)
            #expect(try await f.service.store.claimQueuedReply() == nil)
        }
    }

    @Test func pairedReadersSeeTheSameEligibleMessagesButCannotExchangeTheirSignatures() async throws {
        try await isolated { f in
            let model = f.proposal.modelID
            let local = ModelProfile(name: "Local", kind: .mock, endpoint: "", model: "context-fixture")
            try await f.service.store.update { state in
                state.app.models.append(local)
                state.revise()
            }
            _ = try await Self.ordinarySource("Quote C: private local estimate", service: f.service,
                                              owner: f.owner, modelID: local.id)
            _ = try await Self.ordinarySource("Quote D: for this message only", service: f.service,
                                              owner: f.owner, modelID: model, messageOnly: true)
            _ = try await Self.ordinarySource("Quote E: " + String(repeating: "light panel ", count: 360) + "end.",
                                              service: f.service, owner: f.owner, modelID: model)
            let other = try await Self.ordinarySource("Quote F: second device", service: f.service,
                                                       owner: f.peer, modelID: model)
            let hits = try await f.search()
            let expected = Set(f.sources.map(\.id) + [other.inputMessageID])
            #expect(Set(hits.map(\.source.id)) == expected)
            #expect(hits.allSatisfy { !$0.source.localOnly && $0.source.position == MessageRole.user.rawValue })
            #expect(try await f.search("TW83").isEmpty)
            let second = try await f.search(as: f.peer)
            #expect(Set(second.map(\.source.id)) == expected)
            #expect(Set(second.map(\.source.unsigned)) == Set(hits.map(\.source.unsigned)))
            #expect(Set(second.map(\.source.signature)).isDisjoint(with: hits.map(\.source.signature)))
            let peer = try #require(second.first { $0.source.id == other.inputMessageID }?.source)
            let mixed = f.selecting([f.sources[0], peer])
            for caller in [f.owner, f.peer] {
                await #expect(throws: (any Error).self) { try await f.service.researchPreview(mixed, device: caller) }
            }
            let sourceChat = try #require(f.sources[0].chat)
            let moved = try await f.search(in: sourceChat)
            #expect(Set(moved.map(\.source.id)) == [f.sources[1].id, other.inputMessageID])
            let stale = f.selecting(hits.filter { $0.source.chat != sourceChat }.map(\.source), in: sourceChat)
            await #expect(throws: (any Error).self) { try await f.service.researchPreview(stale, device: f.owner) }
            let review = try await f.service.researchPreview(f.selecting(moved.map(\.source), in: sourceChat), device: f.owner)
            #expect(review.materials == moved)
            #expect(try await f.service.store.claimQueuedReply() == nil)
        }
    }

    @Test func removingOrSwappingRequiredEvidenceCannotSendEvenTheBareQuestion() async throws {
        try await isolated { f in
            let service = f.service
            let id = try await service.researchConfirm(f.review, device: f.owner).id
            let claim = try #require(try await service.store.claimQueuedReply())
            let state = await service.store.snapshot()
            let model = try #require(state.replyProfile(for: claim.run))
            let original = try state.homeResearchPlan(claim, model: model)
            let blocks = original.input.blocks
            // These are mandatory in the frozen research grant, never
            // permission to invoke an ordinary workspace operation.
            let pin = try #require(state.context.requests[id])
            let auth = try WorkspaceSourceAuth(state)
            let frozen = try f.sources.map { try auth.issue($0.unsigned) }
            try #require(blocks.count == 2 && pin.selection?.workspaceSources == frozen)
            #expect(original.dependencies.uses.isEmpty && pin.basis?.workspaceRead?.hasSearchTargets == false)
            #expect(throws: (any Error).self) { try Policy().scope(for: pin, in: state) }
            let registry = ComponentRegistry(workspace: service.host.directory)
            let receiver = Receiver()
            let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                       localModels: service.localModels, client: receiver.client())
            try DispatchPolicy(claim: claim, model: model, plan: original, registry: registry).validate(state)
            for replacement in [[], [blocks[0]], [blocks[1], blocks[0]], [blocks[1], blocks[1]]] {
                let input = original.input.including(replacement, localOnly: false, removalOrder: [])
                let plan = ContextPlan(purpose: .reply, input: input, trace: original.trace,
                                       dependencies: original.dependencies)
                let policy = DispatchPolicy(claim: claim, model: model, plan: plan, registry: registry)
                await #expect(throws: (any Error).self) { try await gateway.invoke(policy) }
            }
            let after = await service.store.snapshot()
            #expect(after.context.calls.values.allSatisfy { $0.taskID != id })
            #expect(receiver.sent.isEmpty)
        }
    }

    @Test func peerSearchRequiresAReceivedReplyAndTheOriginalLiveSubscription() async throws {
        try await isolated { f in
            let pair = try await f.search(as: f.peer)
            try #require(pair.count == 2)
            let sources = pair.map(\.source)
            let peerReview = try await f.service.researchPreview(f.selecting(sources), device: f.peer)
            let before = await f.service.store.snapshot()
            let origin = try #require(before.runs.first { $0.inputMessageID == sources[0].id })
            let call = try #require(before.context.calls.first {
                $0.value.taskID == origin.id && $0.value.purpose == .reply
            }?.key)
            var unconfirmed = before
            unconfirmed.context.calls[call]?.receivedAt = nil
            #expect(throws: (any Error).self) {
                try unconfirmed.researchMaterials(sources, for: f.proposal.chatID, device: f.peer, route: f.review.route)
            }
            let replacement = try await SubscriptionBudgetTests.authorize(f.service, device: f.owner, replace: true)
            let active = try await f.service.enableCloudConnection(#require(replacement.connectionID), deviceID: f.owner)
            let route = try #require(ChatModelRoute(replacement, in: active))
            #expect(route.model == f.review.route.model && route != f.review.route)
            let request = HomeResearchSourceRequest(workspaceID: f.proposal.workspaceID, chatID: f.proposal.chatID,
                modelID: route.modelID, query: "Quote")
            #expect(try await f.service.researchSources(request, device: f.peer).isEmpty)
            await #expect(throws: (any Error).self) { try await f.service.researchConfirm(peerReview, device: f.peer) }
            #expect(try await f.service.store.claimQueuedReply() == nil)
        }
    }

    @Test func revokingTheOtherOriginalsDeviceBeforeDispatchBlocksTheEntireComparison() async throws {
        try await isolated { f in
            let source = try await Self.ordinarySource("Quote F: delivery Tuesday", service: f.service,
                owner: f.peer, modelID: f.proposal.modelID)
            let all = try await f.search()
            let fromPeer = try #require(all.first { $0.source.id == source.inputMessageID })
            let proposal = f.selecting([f.sources[0], fromPeer.source])
            let preview = try await f.service.researchPreview(proposal, device: f.owner)
            let summary = try await f.service.researchConfirm(preview, device: f.owner)
            let claim = try #require(try await f.service.store.claimQueuedReply())
            try #require(claim.run.id == summary.id)
            _ = try await f.service.revoke(f.peer, deviceID: f.owner)
            let receiver = Receiver()
            let status = await Self.execute(f.service, claim: claim, client: receiver.client())
            #expect(status != .completed && receiver.sent.isEmpty)
            let state = await f.service.store.snapshot()
            #expect(!state.context.calls.values.contains { $0.taskID == summary.id })
            #expect(Set(try await f.search().map(\.source.id)) == Set(f.sources.map(\.id)))
            await #expect(throws: (any Error).self) {
                try await f.service.researchDetail(summary.reference, device: f.owner)
            }
        }
    }

    @Test func pausingThenResumingRequiresFreshReviewAndExclusionPermanentlyRetiresThisPair() async throws {
        try await isolated { f in
            let source = f.sources[0]
            let scope = ContextScope.chat(try #require(source.chat))
            try await Self.edit(f.service, .automatic(scope, false), by: f.peer)
            #expect(try await f.search().map(\.source.id) == [f.sources[1].id])
            await #expect(throws: (any Error).self) { try await f.service.researchPreview(f.proposal, device: f.owner) }
            try await Self.edit(f.service, .automatic(scope, true), by: f.peer)
            await #expect(throws: (any Error).self) { try await f.service.researchConfirm(f.review, device: f.owner) }
            await #expect(throws: (any Error).self) { try await f.service.researchPreview(f.proposal, device: f.owner) }
            let hits = try await f.search()
            let pair = try f.sources.map { origin in try #require(hits.first { $0.source.id == origin.id }).source }
            let fresh = try await f.service.researchPreview(f.selecting(pair), device: f.owner)
            #expect(fresh.token != f.review.token && fresh.materials?.map(\.text) == Self.quotes)
            try await Self.edit(f.service, .exclude(source.id, true), by: f.peer)
            try await Self.edit(f.service, .exclude(source.id, false), by: f.peer)
            await #expect(throws: (any Error).self) { try await f.service.researchConfirm(fresh, device: f.owner) }
            let reopened = try await f.reopen()
            let search = HomeResearchSourceRequest(workspaceID: f.proposal.workspaceID, chatID: f.proposal.chatID,
                modelID: f.proposal.modelID, query: "Quote")
            let current = try await reopened.researchSources(search, device: f.owner)
            #expect(current.map(\.source.id) == [f.sources[1].id])
            await #expect(throws: (any Error).self) { try await reopened.researchPreview(fresh.proposal, device: f.owner) }
            #expect(try await reopened.store.claimQueuedReply() == nil)
        }
    }

    enum Withdrawal: CaseIterable, Sendable { case beforeSend, duringSend, afterReply }

    @Test(arguments: Withdrawal.allCases)
    func aRestoredSourceNeverRevivesTheOriginalApprovalOrReport(_ timing: Withdrawal) async throws {
        try await isolated { f in
            let receipt = try await f.service.researchConfirm(f.review, device: f.owner)
            let reference = receipt.reference
            let claim = try #require(try await f.service.store.claimQueuedReply())
            let scope = ContextScope.chat(try #require(f.sources[1].chat))
            @Sendable func withdraw() async throws {
                try await Self.edit(f.service, .automatic(scope, false), by: f.peer)
                try await Self.edit(f.service, .automatic(scope, true), by: f.peer)
            }
            if timing == .beforeSend { try await withdraw() }
            let receiver = Receiver()
            let client = receiver.client {
                if timing == .duringSend { try await withdraw() }
            }
            let status = await Self.execute(f.service, claim: claim, client: client)
            if timing == .afterReply {
                try #require(status == .completed)
                let detail = try await f.service.researchDetail(reference, device: f.owner)
                #expect(detail.answer == Self.report)
                let available = await f.service.store.snapshot().chatState(for: f.peer)
                let chat = try #require(available.chats.first { $0.id == receipt.chatID })
                #expect(chat.messages.map(\.text) == [Self.question, Self.report])
                try await withdraw()
            } else {
                #expect(status != .completed)
            }
            let expectedSends = timing == .beforeSend ? 0 : 1
            #expect(receiver.sent.count == expectedSends)
            let state = await f.service.store.snapshot()
            let calls = state.context.calls.values.filter { $0.taskID == receipt.id && $0.dispatchedAt != nil }
            #expect(calls.count == expectedSends)
            #expect(state.automaticEpochs?[scope] != nil && state.disabledMemory?.contains(scope) != true)
            if timing != .afterReply {
                #expect(state.context.requests[receipt.id]?.homeResearch?.answerDigest == nil)
                #expect(state.app.chats.first { $0.id == receipt.chatID }?.messages.contains { $0.text == Self.report } != true)
            }
            try await checkWithdrawn(receipt, fixture: f, service: f.service)
            let reopened = try await f.reopen()
            try await checkWithdrawn(receipt, fixture: f, service: reopened)
            #expect(try await reopened.store.claimQueuedReply() == nil)
        }
    }

    private func checkWithdrawn(_ receipt: HomeResearchSummary, fixture: Fixture, service: AidesService) async throws {
        let state = await service.store.snapshot()
        let reference = receipt.reference
        for device in [fixture.owner, fixture.peer] {
            let home = try await service.homeSnapshot(device)
            #expect(home.research?.contains { $0.reference == reference } != true)
            await #expect(throws: (any Error).self) { try await service.researchDetail(reference, device: device) }
            let app = state.chatState(for: device)
            let chat = try #require(app.chats.first { $0.id == receipt.chatID })
            #expect(chat.messages.first?.text == Self.question)
            #expect(!String(decoding: try AppJSON.encoder().encode(app), as: UTF8.self).contains(Self.report))
            if let answer = chat.messages.first(where: { $0.id == receipt.id }) {
                #expect(answer.text == "The source is no longer available.")
            }
        }
        await #expect(throws: (any Error).self) { try await service.researchConfirm(fixture.review, device: fixture.owner) }
    }
}
