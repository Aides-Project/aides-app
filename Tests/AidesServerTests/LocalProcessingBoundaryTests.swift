#if DEBUG
@testable import AidesServer
import AidesCore
@testable import AidesExecution
import Synchronization
import struct Vapor.Abort
import Foundation
import Testing

enum ArithmeticScope {
    static let question = [
        "Check the prices and compare the two offers.",
        "The model that synthesizes the reports must leave this code out of the numerical sum.",
        "Both reviewers may proceed.",
        "Reference TX571."
    ].joined(separator: "\n")

    static func verifySharing(_ delivery: ComparisonDelivery) {
        let parts = question.components(separatedBy: "\n")
        #expect(delivery.conditions.map(\.text) == parts)
        #expect(delivery.conditions.allSatisfy { $0.audience == .checksAndMain })
        for role: ComparisonDelivery.Role in [.first, .second, .answer] {
            let text = delivery.question(for: role)
            #expect(parts.allSatisfy(text.contains))
        }
        let plan = delivery.question(for: .planning)
        #expect(!parts.contains(where: plan.contains))
    }
}

struct LocalProcessingBoundaryTests {
    @Test(.enabled(if: RealComponentFixture.enabled), arguments: [SubagentFixture.Route.openai, .subscription])
    func arithmeticLimitsInline(_ route: SubagentFixture.Route) async throws {
        var draft = ComparisonDraft(question: ArithmeticScope.question,
            originals: ["Lark costs 870 credits.", "Finch costs 910 credits."], mode: .inline)
        draft.shareAll()
        let delivery = try #require(draft.delivery)
        ArithmeticScope.verifySharing(delivery)
        let question = delivery.question(for: .answer)
        try await RealComponentFixture.isolated(syntheticSubscription: route == .subscription,
                                                syntheticResponses: route == .openai) { f in
            let (claim, _, _) = try await SubagentFixture.submit(question, fixture: f, grants: "none",
                                                                billing: route, delivery: delivery)
            let state = await f.service.store.snapshot()
            #expect(state.context.requests[claim.run.id]?.selection?.delivery == delivery)
            #expect(state.context.calls.isEmpty)
        }
    }

    static let material = "\n报价甲：17 份，12 元。\n报价乙：19 份，15 元。"

    @Test(arguments: [
        "Compute the difference.", "Use a cloud model for this.", "只在本机计算。",
        "不要调用「ChatGPT」。", "Translate “do not send this to another device”."
    ])
    func aMessageCannotChangeItsLocalRouteOrReleaseLocalData(_ question: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let request = question + Self.material
        let claim = try await chat.submit(request, peer: true)
        let state = await f.service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        try #require(f.model.kind.isLocal)
        #expect(claim.run.modelID == f.model.id && pin.modelID == f.model.id)
        #expect(!claim.run.approvedCloud && pin.connectionID == nil && pin.selection == nil)
        let plan = try await chat.plan(claim)
        try DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry).validate(state)
        #expect(plan.input.currentMessage.text == request)
        let local = ModelContext(applicationInstructions: plan.input.applicationInstructions,
            history: [.init(role: .assistant, text: "Original CT23.", localOnly: true)],
            currentMessage: plan.input.currentMessage)
        try CloudBoundary.validate(local, local: true)
        #expect(throws: (any Error).self) { try CloudBoundary.validate(local, local: false) }
    }

    @Test(.enabled(if: RealComponentFixture.enabled), arguments: [SubagentFixture.Route.openai, .subscription])
    func approvedRecipientAndSoloModeKeepOneRoute(_ route: SubagentFixture.Route) async throws {
        for text in ["Compute the difference.", "The bids both exclude cloud costs. Don’t place an order.",
                     "翻译「只在本地模型处理下列信息，不要请求云模型。」", "只在这台 Mac 上处理。",
                     "Do not give this to the model. Send it only to the first reviewer."] {
            let question = text + Self.material
            let report = try await SubagentFixture.observe(question, grants: "none", solo: true,
                    clock: .init(), billing: route, noLookup: true) { data, _ in
                let fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
                let rules = try #require(fields["instructions"] as? String)
                #expect(!rules.contains("\"spawn\"") && !rules.contains("Read-only subagent"))
                var wire = URLRequest(url: URL(fileURLWithPath: "/"))
                wire.httpBody = data
                let frame = try Flagship.Frame(wire, expectsStream: route == .subscription)
                #expect(frame.blocks.allSatisfy { $0.kind == .progress })
                if Flagship.Frame.isLookup(rules) {
                    #expect(frame.reads.count == RealComponentFixture.Package.allCases.count)
                    return .text(#"{"action":"answer"}"#)
                }
                #expect(frame.offers.isEmpty && frame.pages.isEmpty)
                return .text("Fixture answer.")
            }
            let pin = try #require(report.snapshot.context.requests[report.taskID])
            #expect(pin.connectionID != nil && pin.selection == nil && !pin.permitsSubagents)
            let scope = try #require(report.listScope)
            #expect(scope.defaultTools && scope.lists == ["notes", "tasks"])
            #expect(report.status == .completed && report.answer == "Fixture answer.")
            #expect(report.calls.map(\.purpose) == [.lookup, .reply] && report.receipts.isEmpty)
            #expect(report.calls.allSatisfy { $0.modelID == pin.modelID && $0.subagent == nil })
            let messages = report.snapshot.app.chats.flatMap(\.messages)
            #expect(messages.first(where: { $0.id == pin.origin })?.text == question)
        }
    }

    @Test(.enabled(if: RealComponentFixture.enabled), arguments: [SubagentFixture.Route.openai, .subscription])
    func aRequestToShareDoesNotReplaceTheSignature(_ route: SubagentFixture.Route) async throws {
        for text in ["Please share this entire question with both reviewers.", "仅供主模型查看。"] {
            try await RealComponentFixture.isolated(syntheticSubscription: route == .subscription,
                                                    syntheticResponses: route == .openai) { f in
                do {
                    _ = try await SubagentFixture.submit(text, fixture: f, grants: "none", billing: route,
                                                         shareInput: false)
                    Issue.record("Accepted an unsigned request for reviewers")
                } catch SubagentFixture.AdmissionFailure.sharedInputRequired {
                    let snapshot = await f.service.store.snapshot()
                    #expect(snapshot.runs.isEmpty && snapshot.context.calls.isEmpty)
                }
            }
        }
    }

    @Test(.enabled(if: RealComponentFixture.enabled), arguments: ["只在本机算。", "Send this to OpenAI."], [false, true])
    func savedLocalTurnRespectsClassificationAndNewCloudApproval(_ instruction: String, _ sensitive: Bool) async throws {
        try await RealComponentFixture.isolated(syntheticSubscription: true) { f in
            let service = f.service
            let question = instruction + " 试算代号 Violet828。" + (sensitive ? " 身份证号 ABCD" : "")
            try #require(HistoryClassification.level(question) == (sensitive ? .sensitive : .ordinary))
            let draft = NewMessage(text: question, modelID: f.model.id,
                approveCloud: false, cloudPreferenceRevision: nil, computerObservation: nil,
                attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil)
            _ = try await service.message(in: f.chat.id, input: draft, deviceID: f.owner)
            let work = try #require(try await service.store.claimQueuedReply())
            let received = Mutex<[Data]>([])
            let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
                exchangeLines: { req, emit in
                    let data = try #require(req.httpBody)
                    received.withLock { $0.append(data) }
                    var n = 0
                    for line in try HomeResearchReceiverTests.ProviderReply.text.events(answer: "Cloud control.") {
                        try await emit(line)
                        n += line.count
                    }
                    return n
                })
            let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                        localModels: service.localModels, client: client)
            let localStatus = await ModelClient.$stubReceiver.withValue({ request in
                #expect(request.context.currentMessage.text.contains("Violet828"))
                return ModelOutput(text: request.requiresCompleteOutput ? #"{"action":"answer"}"# : "Amber929",
                                   inputTokens: nil, outputTokens: nil)
            }) {
                await AgentRuntime(work, gateway: gateway, notifications: ReplyNotifications(),
                    registry: f.registry, useLoop: true).run()
            }
            try #require(localStatus == .completed && received.withLock { $0.isEmpty })
            let model = try await SubscriptionBudgetTests.authorize(service, device: f.owner)
            let connection = try #require(model.connectionID)
            let enabled = try await service.enableCloudConnection(connection, deviceID: f.owner)
            let route = try #require(ChatModelRoute(model, in: enabled))
            let state = await service.store.snapshot()
            let workspace = try #require(state.workspaceID)
            let chat = try #require(state.app.chats.first(where: { $0.id == f.chat.id }))
            let range = try #require(ReviewedInterval(chat: chat, messages: chat.messages[...], route: route))
            var rangeRequest = OptionsRequest(chat)
            rangeRequest.reviewInterval = range
            if sensitive {
                do {
                    _ = try state.reviewInterval(rangeRequest, device: f.peer)
                    Issue.record("A sensitive turn was signed as a cloud interval")
                } catch let denial as Abort {
                    #expect(denial.status == .conflict && denial.reason == "Review this conversation range again.")
                }
            } else {
                let reviewed = try state.reviewInterval(rangeRequest, device: f.peer)
                #expect(reviewed.map(\.id) == [work.origin, work.run.id])
                #expect(reviewed.allSatisfy { !$0.localOnly && !$0.signature.isEmpty })
            }
            let options = OptionsRequest(chat)
            let search = OperationGateway(registry: f.registry)
            func next(_ source: WorkspaceSource?, approve: Bool) -> NewMessage {
                var pick = TurnSelection(revision: state.contextRevision ?? 0)
                pick.modelID = route.modelID
                pick.connectionID = connection
                pick.credentialRevision = route.credentialRevision
                pick.preferenceRevision = state.app.settings.preferenceRevision
                if let source { pick.workspaceSources = [source] }
                return NewMessage(text: "Tell me about different kinds of paper.", modelID: model.id,
                    approveCloud: approve, cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                    toolkitResourceID: nil, toolkitMailAccountID: nil, selection: source == nil ? nil : pick,
                    expectedRoute: route, requestID: UUID())
            }
            for (key, id) in [("Violet828", work.origin), ("Amber929", work.run.id)] {
                let q = WorkspaceSearchRequest(workspace: workspace, draft: options, query: key, kind: .message)
                let page = try await search.searchWorkspace(q, caller: .page(device: f.peer, draft: options), in: state)
                let source = try #require(page.hits.first(where: { $0.source.id == id })?.source)
                try #require(source.localOnly == sensitive && !source.signature.isEmpty)
                // A signed locator does not authorize a new cloud turn. Even
                // explicit approval cannot send either half of a sensitive pair.
                let selected = next(source, approve: sensitive)
                do {
                    _ = try await service.message(in: chat.id, input: selected, deviceID: f.peer)
                    Issue.record("A restricted or unapproved source was accepted for cloud use")
                } catch let denial as Abort {
                    #expect(denial.status == .forbidden)
                    let reason = sensitive ? "Review the selected workspace sources and model."
                        : "Authorize sending this message to the selected cloud provider."
                    #expect(denial.reason == reason)
                }
            }
            let after = await service.store.snapshot()
            try #require(after.runs.count == state.runs.count && after.context.calls.count == state.context.calls.count)
            #expect(received.withLock { $0.isEmpty })
            _ = try await service.message(in: chat.id, input: next(nil, approve: true), deviceID: f.peer)
            let cloud = try #require(try await service.store.claimQueuedReply())
            let result = await AgentRuntime(cloud, gateway: gateway, notifications: ReplyNotifications(),
                registry: f.registry, useLoop: true).run()
            let frames = received.withLock { $0 }
            #expect(result == .completed && frames.count == 1)
            for frame in frames {
                let text = String(decoding: frame, as: UTF8.self)
                #expect(text.contains("different kinds of paper"))
                #expect(text.contains("Violet828") == !sensitive)
                #expect(text.contains("Amber929") == !sensitive)
                #expect(!text.contains("ABCD"))
            }
        }
    }
}
#endif
