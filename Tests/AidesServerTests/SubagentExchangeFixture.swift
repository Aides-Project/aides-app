#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing
import Synchronization
import struct Vapor.Abort

/// Only the provider transport, subscription and data are synthetic.
enum SubagentFixture {
    enum Route: String, Sendable, Encodable { case subscription, openai }

    // Only report an admission rejection when the disposable host has neither
    // accepted a run nor dispatched anything. Never retry with weaker consent.
    enum AdmissionFailure: String, Error { case sharedInputRequired, scopedInputRequired, grantRejected, sourceConflict, notAdmitted, notClaimed }

    struct Receipt: Encodable, Sendable {
        let id: UUID
        let package: String
        let status: String
    }

    struct ListScope: Encodable, Sendable {
        let policy: Int?
        let defaultTools: Bool
        let messageOnly: Bool
        let lists: [String]
    }

    struct Report: Sendable {
        let taskID: UUID
        let status: WorkStatus
        let answer: String?
        let calls: [ModelCallRecord]
        let receipts: [Receipt]
        let events: [TaskProgress]
        let snapshot: ServerState
        // Other replay fixtures share Report but do not install these lists.
        var listScope: ListScope? = nil
    }

    static func runPair(_ delivery: ComparisonDelivery,
                        provider: @escaping @Sendable (Data) async throws -> String) async throws -> Report {
        try await observe(delivery.question(for: .answer), grants: "none", solo: false,
                          clock: .init(), delivery: delivery) { body, _ in
            .text(try await provider(body))
        }
    }

    static func run(_ question: String, grants: String = "both", solo: Bool = false, clock: LookupClock = .init(),
                    setup: @escaping @Sendable (RealComponentFixture, ClaimedReply) async throws -> Void = { _, _ in },
                    provider: @escaping @Sendable (Data) async throws -> String) async throws -> Report {
        try await observe(question, grants: grants, solo: solo, clock: clock, setup: setup) { body, _ in .text(try await provider(body)) }
    }

    static func submit(_ question: String, fixture f: RealComponentFixture, grants: String = "both", solo: Bool = false,
                       billing: Route = .subscription, noLookup: Bool = false, verifyRefusal: String? = nil,
                       delivery: ComparisonDelivery? = nil, shareInput: Bool = true, messageOnly: Bool = false)
        async throws -> (ClaimedReply, [RealComponentFixture.Enabled], ServerState) {
        try #require(["both", "tasks", "notes", "none"].contains(grants))
        guard !noLookup || grants == "none" else { throw SubagentAPI.Failure.invalidFixture }
        let tasks = try await f.install(.tasks, eligibleForSubscription: true)
        let notes = try await f.install(.notes, eligibleForSubscription: true)
        let sources = [tasks, notes]
        let selected = sources.filter { grants == "both" || grants == $0.package.rawValue }
        let service = f.service
        let connection: UUID
        switch billing {
        case .subscription:
            let plan = try await SubscriptionBudgetTests.authorize(service, device: f.owner)
            connection = try #require(plan.connectionID)
        case .openai:
            connection = try await SubagentAPI.connection(f)
        }
        let enabled = try await service.enableCloudConnection(connection, deviceID: f.owner)
        let profile = try #require(enabled.chatModels.first { $0.connectionID == connection })
        if billing == .openai {
            try #require(profile.kind == .openAI && profile.model == SubagentAPI.model)
        }
        let route = try #require(ChatModelRoute(profile, in: enabled))
        let initial = await service.store.snapshot()
        var consent = TurnSelection(revision: initial.contextRevision ?? 0)
        consent.modelID = route.modelID
        consent.connectionID = route.connectionID
        consent.credentialRevision = route.credentialRevision
        consent.preferenceRevision = initial.app.settings.preferenceRevision
        if messageOnly {
            guard noLookup, solo else { throw SubagentAPI.Failure.invalidFixture }
            consent.messageOnly = true
        }
        consent.lookup = !noLookup
        consent.approved = selected.map(\.connector)
        if !solo && !noLookup { consent.subagents = true }
        if consent.subagents == true && shareInput && delivery == nil {
            consent.sharedSubagentInput = SharedSubagentInput(question)
        }
        if let delivery {
            guard !solo, !noLookup, grants == "none", selected.isEmpty,
                  delivery.isValid(question: question, originals: delivery.originals, mode: .inline)
            else { throw SubagentAPI.Failure.invalidFixture }
            consent.delivery = delivery
        }
        let input = NewMessage(text: question, modelID: route.modelID, approveCloud: true,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, selection: noLookup && !messageOnly ? nil : consent, expectedRoute: route, requestID: UUID())
        do {
            _ = try await service.message(in: f.chat.id, input: input, deviceID: f.peer)
        } catch {
            let end = await service.store.snapshot()
            guard end.runs.isEmpty, end.context.calls.isEmpty,
                  end.app.chats.first(where: { $0.id == f.chat.id })?.messages.isEmpty == true else { throw error }
            if let verifyRefusal {
                let refusal = try #require(error as? Abort)
                try #require(refusal.status.code == 400 && refusal.reason == verifyRefusal)
            }
            // Match only the host's explicit read-only refusal. A generic
            // conflict (e.g. stale route) must never count as a grant check.
            if let abort = error as? Abort {
                if abort.status.code == 409, abort.reason == SharedSubagentGrant.pairNotice,
                   consent.sharedSubagentInput != nil, !ComparisonLayout.permitsWholeReview(question) {
                    throw AdmissionFailure.scopedInputRequired
                }
                if abort.status.code == 409, abort.reason == SharedSubagentGrant.notice {
                    throw AdmissionFailure.sharedInputRequired
                }
                if consent.subagents == true, abort.status.code == 409,
                   ["Remove the read-only checks or review this message and its sources.",
                    "Review the model and sources for these read-only checks."].contains(abort.reason) {
                    throw AdmissionFailure.grantRejected
                }
                if abort.status.code == 400,
                   abort.reason == "Remove conflicting sources or clarify which materials to use." {
                    throw AdmissionFailure.sourceConflict
                }
            }
            throw AdmissionFailure.notAdmitted
        }
        guard let claim = try await service.store.claimQueuedReply() else { throw AdmissionFailure.notClaimed }
        return (claim, sources, initial)
    }

    static func observe(_ question: String, grants: String, solo: Bool, clock: LookupClock, billing: Route = .subscription,
                        noLookup: Bool = false, verifyRefusal: String? = nil, delivery: ComparisonDelivery? = nil,
                        shareInput: Bool = true, subscriptionWindow: Int = 65_536, messageOnly: Bool = false,
                        setup: @escaping @Sendable (RealComponentFixture, ClaimedReply) async throws -> Void = { _, _ in },
                        provider: @escaping @Sendable (Data, TaskProgressPage) async throws -> SubagentAPI.Reply) async throws -> Report {
        return try await RealComponentFixture.isolated(syntheticSubscription: billing == .subscription,
                                                       syntheticResponses: billing == .openai,
                                                       subscriptionWindow: subscriptionWindow) { f in
            let (claim, sources, initial) = try await submit(question, fixture: f, grants: grants, solo: solo,
                billing: billing, noLookup: noLookup, verifyRefusal: verifyRefusal, delivery: delivery,
                shareInput: shareInput, messageOnly: messageOnly)
            let service = f.service
            let task = claim.run.id
            // Record the actual ceiling before any mid-run withdrawal. This is
            // an audit of the run, never an extra source of grants on recovery.
            let admitted = await service.store.snapshot()
            let pin = try #require(admitted.context.requests[task])
            let basis = try #require(pin.basis)
            try #require(pin.selection?.delivery == delivery)
            let (_, catalog) = try OperationGateway(registry: f.registry).runCatalog(
                for: pin, in: admitted, local: false, checking: nil)
            let conditions = ReadConditions(pin)
            var bindings = [UUID: String]()
            for action in catalog.operations where conditions.permits(action) {
                let id = action.binding.id
                let item = try #require(sources.first { $0.connector == id })
                try #require(action.binding.component == item.key && action.binding.area == f.area.id)
                try #require(admitted.components.settings[id]?["dataset"]?.uuid == item.dataset)
                try #require(action.id == "list" && ReadConditions.list(action) && !action.mutatingAction)
                if basis.defaultTools {
                    try #require(pin.permitsDefaultTools && basis.permitsAreaTool(id))
                } else {
                    try #require(conditions.selected.contains(id) && (grants == "both" || grants == item.package.rawValue))
                }
                bindings[id] = item.package.rawValue
            }
            let scope = ListScope(policy: basis.selectionPolicy, defaultTools: basis.defaultTools,
                                  messageOnly: pin.selection?.messageOnly == true, lists: bindings.values.sorted())
            try await setup(f, claim)
            let device = f.peer
            // Successful completion purges ephemeral excerpt rows. Observe
            // their identities while the synthetic transport is still live.
            let observed = Mutex([UUID: CJ]())
            let receiveBody: @Sendable (Data) async throws -> SubagentAPI.Reply = { body in
                let progress = try await service.taskProgress(task, after: 0, deviceID: device)
                let rows = await service.store.snapshot().agentReceipts(task)
                observed.withLock { for (id, row) in rows { $0[id] = row } }
                let result = try await provider(body, progress)
                try Task.checkCancellation()
                return result
            }
            let client = ModelClient(exchange: { request in
                guard billing == .openai else { throw SubagentAPI.Failure.unexpectedWire }
                let reply = try await receiveBody(SubagentAPI.body(request))
                return try reply.payload()
            }, exchangeLines: { request, receive in
                guard billing == .subscription else { throw SubagentAPI.Failure.unexpectedWire }
                let body = try #require(request.httpBody)
                try #require(request.url?.absoluteString == ChatGPTPlan.resource + "/responses")
                try #require(request.httpMethod == "POST")
                let fields = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
                try #require(Set(fields.keys) == ["model", "input", "instructions", "stream", "store"])
                try #require(fields["model"] as? String == "gpt-example")
                try #require(fields["store"] as? Bool == false)
                _ = try Flagship.Frame(request) // Validate role data. Export original bytes.
                guard case .text(let value) = try await receiveBody(body) else { throw SubagentAPI.Failure.invalidResponse }
                var count = 0
                for line in try HomeResearchReceiverTests.ProviderReply.text.events(answer: value) {
                    try await receive(line)
                    count += line.count
                }
                return count
            })
            let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                       localModels: service.localModels, client: client)
            let status = await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                registry: f.registry, clock: clock, useLoop: true).run()
            let end = await service.store.snapshot()
            for item in sources {
                let original = try #require(initial.components.datasets[item.dataset])
                let current = try #require(end.components.datasets[item.dataset])
                try #require(original.revision == current.revision && original.records == current.records)
            }
            let progress = try await service.taskProgress(task, after: 0, deviceID: device)
            let rows = observed.withLock { seen in
                for (id, row) in end.agentReceipts(task) { seen[id] = row }
                return seen
            }
            let receipts = try rows.map { id, row in
                let binding = try #require(row["binding"]?.uuid)
                let name = try #require(bindings[binding])
                let state = try #require(row["status"]?.text)
                try #require(state == "excerpt")
                let preview = try #require(row["preview"]?.stringValue)
                try #require(row["resultDigest"] == .string(LocalImport.digest(Data(preview.utf8))))
                return Receipt(id: id, package: name, status: state)
            }
            let calls = end.context.calls.values.filter { $0.taskID == task && $0.dispatchedAt != nil }
                .sorted { $0.reservedAt < $1.reservedAt }
            let chat = try #require(end.chatState(for: device).chats.first { $0.id == claim.chatID })
            let message = chat.messages.last
            let answer = message?.role == .assistant ? message?.text : nil
            try #require(status != .completed || answer != nil)
            try #require(end.runs.map(\.id) == [task])
            try #require(calls.allSatisfy { $0.attemptID == claim.owner.attemptID && $0.modelID == claim.run.modelID })
            return Report(taskID: task, status: status, answer: answer, calls: calls,
                          receipts: receipts, events: progress.events, snapshot: end, listScope: scope)
        }
    }
}

@Suite(.serialized, .enabled(if: RealComponentFixture.enabled &&
    ProcessInfo.processInfo.environment["AIDES_SUBAGENT_HANDOFF"] == nil))
struct SubagentExchangeScopeTests {
    enum Mode: CaseIterable, Sendable { case tasks, noSelection, messageOnly, team }

    @Test(arguments: Mode.allCases, [SubagentFixture.Route.subscription, .openai])
    func receiptsFollowTheAdmittedLists(_ mode: Mode, route: SubagentFixture.Route) async throws {
        let ordinary = mode == .tasks || mode == .noSelection
        let omitted = mode == .noSelection || mode == .messageOnly
        let check = ColumnChecks([.notes: "body"], grants: [.notes, .tasks], solo: true, names: [.notes: "Lake"])
        let report = try await SubagentFixture.observe("Check the body of Lake in Notes.",
            grants: omitted ? "none" : "tasks", solo: mode != .team && mode != .noSelection,
            clock: .init(), billing: route, noLookup: omitted, messageOnly: mode == .messageOnly) { body, _ in
            if ordinary { return .text(try await check.receive(body, stream: route == .subscription)) }
            var request = URLRequest(url: URL(fileURLWithPath: "/"))
            request.httpBody = body
            let frame = try Flagship.Frame(request, expectsStream: route == .subscription)
            let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let rules = try #require(json["instructions"] as? String)
            #expect(!String(decoding: body, as: UTF8.self).contains("Drift"))
            if Flagship.Frame.isLookup(rules) {
                #expect(mode == .team && frame.reads.count == 1)
                #expect(frame.reads.first?.name.contains("Tasks") == true)
                return .text(#"{"action":"answer"}"#)
            }
            #expect(frame.reads.isEmpty)
            return .text("No check made.")
        }
        try #require(report.status == .completed)
        let scope = try #require(report.listScope)
        #expect(scope.policy == 3 && scope.defaultTools == ordinary)
        #expect(scope.messageOnly == (mode == .messageOnly))
        #expect(scope.lists == (ordinary ? ["notes", "tasks"] : mode == .team ? ["tasks"] : []))
        #expect(report.receipts.map(\.package) == (ordinary ? ["notes"] : []))
        #expect(report.calls.allSatisfy { $0.subagent == nil })
        if ordinary {
            #expect(await check.delivered == [.notes: [.string("Drift")]])
        } else {
            #expect(report.calls.map(\.purpose) == (mode == .team ? [.lookup, .reply] : [.reply]))
        }
    }
}
#endif
