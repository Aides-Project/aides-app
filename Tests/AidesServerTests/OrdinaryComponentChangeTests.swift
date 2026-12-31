import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

/// A deliberately local, unselected table. The host must carry an actual
/// approval through the durable scheduler, then re-open the same projection.
struct OrdinaryComponentChangeTests {
    private func install(_ f: OperationFixture, cloud: Bool = false) async throws -> UUID {
        let registry = ContinuityConversation(fixture: f).registry
        let area = try #require(f.chat.areaID)
        return try await f.service.store.update { state in
            let manifest = #"""
            {"id":"orchids","name":"Orchids","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
            "connectors":[{"id":"garden","name":"Garden","entry":"connector/garden.json"}]}
            """#
            let connector = #"""
            {"datasets":[{"id":"plants","version":1,"collections":[{"id":"flowers","schema":{"type":"object",
             "properties":{"id":{"type":"string"},"title":{"type":"string"},"shade":{"type":"string"}}}}]}],
             "operations":[
             {"id":"browse","name":"List plants","input":{"type":"object","properties":{"limit":{"type":"integer"}}},
             "output":{"type":"object"},"availability":["agent"],"effects":["read"],
             "execution":{"adapter":"storage","collection":"flowers","action":"list"}},
             {"id":"edit","name":"Set plant shade","input":{"type":"object","properties":{"revision":{"type":"integer"},
             "records":{"type":"array","items":{"type":"object"}}}},"output":{"type":"object"},
             "availability":["agent"],"effects":["update"],
             "execution":{"adapter":"storage","collection":"flowers","action":"commit"}}]}
            """#
            try registry.install(LocalImport(source: "fixture", files: [
                "component.json": Data(manifest.utf8), "connector/garden.json": Data(connector.utf8)
            ]), state: &state)
            let pack = try #require(state.installed?.values.first { $0.manifest.id == "orchids" })
            state.components.areaMembers = [area: [pack.storageKey]]
            var binding = ComponentBinding(area: area, component: pack.storageKey, kind: .connector, entry: "garden")
            binding.eligible = cloud
            let schema = try #require(pack.definition(binding)?["datasets"]?.list.first)
            var table = ComponentDataset(area: area, name: "Botanical index", definition: schema, manager: pack.installation)
            table.records["flowers"] = [.object(["id": .string("X7OrchidHostOnly"), "version": .int(1),
                "title": .string("OrchidNote"), "shade": .string("SaffronSeed")])]
            state.components.datasets[table.id] = table
            try state.bind(binding)
            state.components.settings[binding.id] = .object([
                "dataset": .id(table.id), "operations": .array([.string("browse"), .string("edit")])
            ])
            state.revise()
            return table.id
        }
    }

    private func session(_ claim: ClaimedReply, in service: AidesService, model: ModelProfile,
                         recovering: Bool = false) async throws -> TurnSession {
        let state = await service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: state)
        return try await TurnSession(pin, latest: { await service.store.snapshot() }, work: claim.run, model: model,
            registry: ComponentRegistry(workspace: service.host.directory), base: base, recovering: recovering,
            componentStore: service.store, componentHost: service.host)
    }

    private func read(_ turn: TurnSession) throws -> String {
        let op = try #require(turn.offers.first { $0.op == "read_operation" })
        return RecordBindingTests().read(op.handle, #"{"limit":1}"#, column: "shade")
    }

    @Test(arguments: [true, false])
    func workspaceApprovalAndFreshRead(_ allow: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let table = try await install(f)
        let claim = try await ContinuityConversation(fixture: f).submit("Check the plant then change its shade to IndigoLeaf.")
        let live: @Sendable () async -> ServerState = { await f.service.store.snapshot() }
        var turn = try await session(claim, in: f.service, model: f.model)
        try #require(turn.request.selection == nil && turn.request.basis?.defaultTools == true)
        _ = try turn.plan(.lookup, model: f.model)
        _ = try await turn.evaluate(#"{"requests":[{"op":"search_workspace","query":"OrchidNote"}]}"#, latest: live)
        _ = try turn.plan(.lookup, model: f.model)
        let handle = try #require(turn.offers.first { $0.op == "read_workspace" }?.handle)
        _ = try await turn.evaluate(#"{"requests":[{"op":"read_workspace","handle":"\#(handle)"}]}"#, latest: live)
        _ = try turn.plan(.lookup, model: f.model)
        _ = try await turn.evaluate(read(turn), latest: live)
        let old = try #require(turn.fittedReads?.reads.first)
        let before = try turn.plan(.lookup, model: f.model)
        let preview = try before.input.reviewableText()
        #expect(preview.contains("SaffronSeed") && !preview.contains("X7OrchidHostOnly"))
        let checkpoint = try turn.evidence()
        let priorPreview = try #require((await live()).agentReceipts(claim.run.id).first {
            $0.1["status"] == .string("excerpt") && $0.1["previewDataset"]?.uuid == table
        }?.0)
        let edit = try #require(turn.offers.first { $0.op == "invoke_operation" })
        let cell = try #require(preview.firstMatch(of: /\bc[0-9a-f]{12}\b/).map { String($0.output) })
        let change = #"{"requests":[{"op":"invoke_operation","handle":"\#(edit.handle)","input":{"reviewedCell":"\#(cell)","value":"IndigoLeaf"}}]}"#
        for invalid in [
            change.replacingOccurrences(of: cell, with: cell + "a"),
            change.replacingOccurrences(of: #""value":"IndigoLeaf""#, with: #""value":42"#),
            change.replacingOccurrences(of: #""value":"IndigoLeaf""#, with: #""value":"IndigoLeaf","id":"other""#)
        ] {
            var copy = turn
            await #expect(throws: LookupFailure.self) { try await copy.evaluate(invalid, latest: live) }
            #expect((await live()).agentReceipts(claim.run.id).allSatisfy { $0.1["status"] == .string("excerpt") })
        }
        await #expect(throws: ApprovalWait.self) { try await turn.evaluate(change, latest: live) }
        let details = try await f.service.operationDetails(claim.run.id, device: f.peer)
        let proposal = try #require(details.componentReview)
        let arguments = try #require(proposal["review"]?["arguments"]?.text)
        #expect(arguments.contains("IndigoLeaf") && arguments.contains("X7OrchidHostOnly") && arguments.contains("OrchidNote"))
        #expect(!arguments.contains("reviewedCell"))
        let decision = OperationDecision(id: try proposal.identifier("operationID"), fingerprint: try proposal.field("digest"),
                                         sequence: try #require(details.sequence), approve: allow)
        let resumed = try await AidesService(host: f.service.host)
        let current: @Sendable () async -> ServerState = { await resumed.store.snapshot() }
        _ = try await resumed.decide(claim.run.id, input: decision, device: f.peer)
        await #expect(throws: (any Error).self) {
            try await resumed.decide(claim.run.id, input: decision, device: f.owner)
        }
        #expect((await current()).components.datasets[table]?.revision == 0)
        guard allow else {
            #expect(try await resumed.store.claimQueuedReply() == nil)
            #expect((await current()).components.receipts[decision.id]?["status"] == .string("denied"))
            return
        }
        let next = try #require(try await resumed.store.claimQueuedReply())
        #expect(next.owner.attemptID != claim.owner.attemptID)
        var fresh = try await session(next, in: resumed, model: f.model, recovering: true)
        try await fresh.restore(checkpoint, latest: current)
        try await fresh.continueActions(latest: current)
        let state = await current()
        let receipt = try #require(state.components.receipts[decision.id])
        #expect(state.components.receipts[priorPreview] == nil)
        #expect(receipt["status"] == .string("ok"))
        #expect(receipt["attempt"]?.uuid == claim.owner.attemptID)
        #expect(receipt["approver"]?.uuid == f.peer)
        #expect(receipt["evidence"]?["revision"] == .int(1))
        #expect(state.components.datasets[table]?.records["flowers"]?.first?["version"] == .int(2))
        #expect(fresh.fittedReads == nil)
        let pending = try fresh.plan(.lookup, model: f.model).input.reviewableText()
        #expect(pending.contains("Verified receipt") && !pending.contains("SaffronSeed") && !pending.contains(cell))
        #expect(!fresh.offers.contains { $0.handle == handle })

        // A crash after the transaction can leave only the pre-write
        // checkpoint. Do not re-run the mutation or revive the old field.
        var recovered = try await session(next, in: resumed, model: f.model, recovering: true)
        try await recovered.restore(checkpoint, latest: current)
        try await recovered.continueActions(latest: current)
        _ = try recovered.plan(.lookup, model: f.model)
        let reread = try await recovered.evaluate(read(recovered), latest: current)
        #expect(reread.verified == 1 && !reread.duplicateOnly)
        let verified = try #require(recovered.fittedReads?.reads.first)
        #expect(verified.fingerprint == old.fingerprint && verified.points != old.points)
        _ = try recovered.plan(.lookup, model: f.model)
        let currentEditor = try #require(recovered.offers.first { $0.op == "invoke_operation" })
        let repeated = change.replacingOccurrences(of: edit.handle, with: currentEditor.handle)
        let duplicate = try await recovered.evaluate(repeated, latest: current)
        #expect(duplicate.duplicateOnly && !duplicate.gained)
        let expired = repeated.replacingOccurrences(of: "IndigoLeaf", with: "OtherLeaf")
        await #expect(throws: LookupFailure.self) { try await recovered.evaluate(expired, latest: current) }
        let newProof = try recovered.evidence()
        var reloaded = try await session(next, in: resumed, model: f.model, recovering: true)
        try await reloaded.restore(newProof, latest: current)
        try await reloaded.continueActions(latest: current)
        let plan = try reloaded.plan(.reply, model: f.model)
        let text = try plan.input.reviewableText()
        #expect(text.contains("IndigoLeaf") && !text.contains("SaffronSeed"))
        let finalState = await current()
        try plan.dependencies.validate(reloaded.request, state: finalState, registry: ContinuityConversation(fixture: f).registry)
        #expect(finalState.components.datasets[table]?.revision == 1)
        #expect(finalState.agentReceipts(claim.run.id).filter { $0.1["status"] == .string("ok") }.count == 1)
    }

    enum Interrupted: CaseIterable { case attempt, expiry, approver, missingApproval, parameters, dispatching, unknown }

    @Test(arguments: Interrupted.allCases)
    func changedOrUnconfirmedProposalCannotDispatch(_ change: Interrupted) async throws {
        let f = try await ActionFixture(cloud: false, selected: false, storageOnly: true, paged: true)
        defer { f.base.cleanup() }
        try await f.proposeChange()
        let decision = try await f.review(allow: true)
        _ = try await f.service.decide(f.request.taskID, input: decision, device: f.base.peer)
        _ = try #require(try await f.service.store.claimQueuedReply())
        var recovery = try await f.turn(f.service)
        try await f.service.store.update { state in
            var fields = try #require(state.components.receipts[decision.id]?.objectValue)
            switch change {
            case .attempt: fields["attempt"] = .id(UUID())
            case .expiry: fields["timestamp"] = .int(Int(Date().timeIntervalSince1970) - 301)
            case .missingApproval: fields["approver"] = nil
            case .approver:
                state.app.devices.removeAll { $0.id == f.base.peer }
                state.revokePendingDecisions(by: f.base.peer)
                state.revise()
                return
            case .parameters:
                var payload = try #require(fields["payload"]?.objectValue)
                payload["input"] = .object(["revision": .int(0), "records": .array([
                    .object(["id": .string("other"), "title": .string("Wrong record")])
                ])])
                fields["payload"] = .object(payload)
            case .dispatching: fields["status"] = .string("dispatching")
            case .unknown: fields["status"] = .string("unknown")
            }
            state.components.receipts[decision.id] = .object(fields)
        }
        await #expect(throws: (any Error).self) { try await recovery.continueActions(latest: f.latest) }
        let state = await f.latest()
        #expect(state.components.datasets[f.data]?.revision == 0)
        #expect(state.components.datasets[f.data]?.records["rows"]?.count == 1)
        #expect(state.components.receipts[decision.id]?["status"] != .string("ok"))
        #expect(state.agentReceipts(f.request.taskID).count == 1)
    }
}

#if DEBUG
extension OrdinaryComponentChangeTests {
    /// Only the provider's answer is simulated. The menu, approval, actual
    /// dataset write, dispatch ledger and resumed reply are the normal ones.
    private actor Frames: WebAccess, TerminalAccess {
        static let url = "https://example.org/flower"
        let webFirst: Bool
        private(set) var count = 0
        private(set) var pages = 0

        init(webFirst: Bool) { self.webFirst = webFirst }

        func open(url: String, offset: Int) throws -> WebPage {
            try #require(webFirst && pages == 0 && url == Self.url && offset == 0 && count == 2)
            pages += 1
            return .init(title: "Palette", url: url, text: "WEB-ORCHID-P79", nextOffset: nil)
        }

        func search(query: String) throws -> [WebHit] { throw WebAccessError.denied }
        func start(command: String) throws -> TerminalFrame { throw TerminalAccessError.invalid }
        func read(id: UUID) throws -> TerminalFrame { throw TerminalAccessError.invalid }
        func read(id: UUID, waitSeconds: Int) throws -> TerminalFrame { throw TerminalAccessError.invalid }
        func write(id: UUID, input: String) throws -> TerminalFrame { throw TerminalAccessError.invalid }
        func stop(id: UUID) throws -> TerminalFrame { throw TerminalAccessError.invalid }
        func close() {}

        private func propose(lookup: Bool, blocks: [ContextBlock], text: String) throws -> String {
            count += 1
            #expect(!text.contains("X7OrchidHostOnly"))
            if webFirst {
                switch count {
                case 1:
                    try #require(lookup && pages == 0)
                    return #"{"action":"answer"}"#
                case 2:
                    try #require(!lookup && text.contains("open_url") && pages == 0)
                    return #"{"action":"open_url","url":"\#(Self.url)","offset":0}"#
                case 3:
                    try #require(!lookup && text.contains("WEB-ORCHID-P79") && text.contains("continue_lookup") && pages == 1)
                    return #"{"action":"continue_lookup"}"#
                case 4:
                    try #require(lookup && text.contains("WEB-ORCHID-P79") && !text.contains("SaffronSeed"))
                default: break
                }
            }
            let step = count - (webFirst ? 1 : 0)
            try #require(lookup == (step <= 6))
            let offers = blocks.flatMap { $0.offers ?? [] }
            func handle(_ name: String) throws -> String {
                try #require(offers.first { $0.op == name }?.handle)
            }
            switch step {
            case 1:
                #expect(!text.contains("SaffronSeed"))
                return #"{"requests":[{"op":"search_workspace","query":"OrchidNote"}]}"#
            case 2:
                let hit = try handle("read_workspace")
                return #"{"requests":[{"op":"read_workspace","handle":"\#(hit)"}]}"#
            case 3, 5:
                if step == 3 { #expect(text.contains("SaffronSeed") == !webFirst) }
                else {
                    #expect(text.contains("Verified receipt") && !text.contains("SaffronSeed"))
                    #expect(!text.contains("IndigoLeaf"))
                }
                return RecordBindingTests().read(try handle("read_operation"), #"{"limit":1}"#, column: "shade")
            case 4:
                let edit = try handle("invoke_operation")
                let cell = try #require(text.firstMatch(of: /\bc[0-9a-f]{12}\b/).map { String($0.output) })
                return #"{"requests":[{"op":"invoke_operation","handle":"\#(edit)","input":{"reviewedCell":"\#(cell)","value":"IndigoLeaf"}}]}"#
            case 6, 7:
                #expect(text.contains("Verified receipt") && text.contains("IndigoLeaf") && !text.contains("SaffronSeed"))
                return lookup ? #"{"action":"answer"}"# : "IndigoLeaf"
            default: throw ModelExecutionError.unexpectedResponse
            }
        }

        func local(_ request: ModelRequest) throws -> ModelOutput {
            try #require(request.provider == .stub && request.apiKey == nil)
            let input = request.context
            let answer = try propose(lookup: Flagship.Frame.isLookup(input.applicationInstructions),
                                     blocks: input.blocks, text: input.reviewableText())
            return .init(text: answer, inputTokens: 16, outputTokens: 3)
        }

        func api(_ request: URLRequest) throws -> HTTPPayload {
            let data = try #require(request.httpBody)
            let body = try ComponentJSONDocument.decode(data, path: "synthetic")
            let rules = try #require(body["instructions"]?.stringValue)
            let lookup = Flagship.Frame.isLookup(rules)
            let blocks = lookup ? try Flagship.Frame(request, expectsStream: false).blocks : []
            let answer = try propose(lookup: lookup, blocks: blocks, text: String(decoding: data, as: UTF8.self))
            let result: [String: Any] = ["status": "completed", "output": [["type": "message", "role": "assistant",
                "content": [["type": "output_text", "text": answer]]]], "usage": ["input_tokens": 16, "output_tokens": 3]]
            return HTTPPayload(statusCode: 200, body: try JSONSerialization.data(withJSONObject: result))
        }
    }

    @Test(arguments: [false, true])
    func ordinaryRuntimeReopensApprovalAndVerifiesField(_ cloud: Bool) async throws {
        try await exercise(cloud: cloud, webFirst: false)
    }

    @Test func approvedWebThenApprovedComponentWriteAndFreshVerification() async throws {
        try await exercise(cloud: false, webFirst: true)
    }

    private func exercise(cloud: Bool, webFirst: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let reviewer: PairedReviewClient?
        if webFirst {
            let workspace = try #require(await f.service.store.snapshot().workspaceID)
            let host = f.service.host
            reviewer = PairedReviewClient(f.service, workspace: workspace,
                pairing: try await f.service.pair(code: host.createInvite(), name: "Garden viewer"))
            var registration = DeviceCall(.register, workspace: workspace)
            registration.profile = .init(f.owner, alias: "Garden host", description: host.deviceDescription)
            registration.localProof = try host.createDesktopProof(workspace: workspace, device: f.owner)
            _ = try await f.service.deviceCall(registration, device: f.owner)
        } else { reviewer = nil }
        let dataset = try await install(f, cloud: cloud)
        let model: ModelProfile
        if cloud {
            // Install the synthetic catalog directly. No discovery client or
            // provider credential participates, even when the host reopens.
            let connection = CloudConnection(method: .openAIKey, isEnabled: true, modelCount: 1, credentialRevision: 1)
            model = ModelProfile(name: "Synthetic", kind: .openAI, endpoint: "", model: "fixture",
                                 hasCredential: true, connectionID: connection.id, contextLength: 32_768)
            try await f.service.store.update { state in
                state.app.cloudConnections = [connection]
                state.app.models = [model]
                state.app.settings.defaultModelID = model.id
                state.revise()
            }
            let start = await f.service.store.snapshot()
            try f.service.host.saveAPIKey("fixture-only", for: start.keyFiles(for: connection).id(for: model))
        } else { model = f.model }
        let state = await f.service.store.snapshot()
        let question = webFirst ? "Open the palette page, then check and update the plant shade. Verify the result."
            : "Check the plant and update its shade. Verify the result."
        let input = NewMessage(text: question, modelID: model.id,
            approveCloud: cloud, cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, selection: nil,
            expectedRoute: ChatModelRoute(model, in: state.app), requestID: UUID())
        _ = try await WorkspaceSession.$current.withValue(reviewer?.session) {
            try await f.service.message(in: f.chat.id, input: input, deviceID: reviewer?.id ?? f.peer)
        }
        let first = try #require(try await f.service.store.claimQueuedReply())
        let frames = Frames(webFirst: webFirst)
        let client = ModelClient(exchange: { try await frames.api($0) },
                                 exchangeLines: { _, _ in throw ModelExecutionError.unavailable })
        @Sendable func run(_ service: AidesService, _ claim: ClaimedReply) async -> WorkStatus {
            let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                       localModels: service.localModels, client: client)
            let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                       registry: ContinuityConversation(fixture: f).registry, useLoop: true,
                                       web: frames, terminal: frames)
            return await ModelClient.$stubReceiver.withValue({ try await frames.local($0) }) { await runtime.run() }
        }
        let task = first.run.id
        let job = Task { await run(f.service, first) }
        defer { job.cancel() }
        if let reviewer {
            let (prompt, proof) = try await reviewer.pending(task)
            try #require(prompt.requester == reviewer.id && prompt.attempt == first.owner.attemptID)
            try #require(prompt.task == task && prompt.action == "open_url" && prompt.value == Frames.url)
            try #require(prompt.offset == 0 && prompt.offer.host == f.owner && prompt.modelID == model.id)
            try #require(await frames.pages == 0)
            try await reviewer.decide(prompt, proof: proof, allow: true)
        }
        let pause = await job.value
        let waiting = await f.service.store.snapshot()
        try #require(pause == .waiting && waiting.runs.first?.error == "componentApproval",
                     "\(waiting.runs.first?.error ?? "No component approval")")
        #expect(await frames.count == (webFirst ? 5 : 4))
        #expect(await frames.pages == (webFirst ? 1 : 0))
        #expect(waiting.components.datasets[dataset]?.revision == 0)
        if webFirst {
            try #require(waiting.canContinueReviewedHostActions(task))
            let runIndex = try #require(waiting.runs.firstIndex { $0.id == task })
            var uncertain = waiting
            uncertain.runs[runIndex].hostReview?.status = .unknown
            #expect(!uncertain.canContinueReviewedHostActions(task))
            var unpaired = waiting
            unpaired.runs[runIndex].hostReview?.credentialSeal = nil
            #expect(!unpaired.canContinueReviewedHostActions(task))
        }
        let reopened = try await AidesService(host: f.service.host)
        let detail = try await reopened.operationDetails(task, device: f.owner)
        let proposal = try #require(detail.componentReview)
        let arguments = try #require(proposal["review"]?["arguments"]?.text)
        #expect(arguments.contains("IndigoLeaf") && arguments.contains("X7OrchidHostOnly") && !arguments.contains("WEB-ORCHID-P79"))
        let decision = OperationDecision(id: try proposal.identifier("operationID"), fingerprint: try proposal.field("digest"),
                                         sequence: try #require(detail.sequence), approve: true)
        _ = try await reopened.decide(task, input: decision, device: f.owner)
        if webFirst {
            let queued = await reopened.store.snapshot()
            try #require(queued.canContinueReviewedHostActions(task))
            #expect(queued.components.datasets[dataset]?.revision == 0)
        }
        let next = try #require(try await reopened.store.claimQueuedReply())
        try #require(next.run.id == first.run.id && next.owner.attemptID != first.owner.attemptID)
        let status = await run(reopened, next)
        let end = await reopened.store.snapshot()
        try #require(status == .completed, "\(end.runs.first?.error ?? "Missing answer")")
        #expect(end.components.datasets[dataset]?.revision == 1)
        #expect(end.components.datasets[dataset]?.records["flowers"]?.first?["shade"] == .string("IndigoLeaf"))
        #expect(end.app.chats.first?.messages.last?.text == "IndigoLeaf")
        #expect(end.agentReceipts(task).count == 1)
        #expect(end.components.receipts[decision.id]?["status"] == .string("ok"))
        #expect(end.components.receipts[decision.id]?["payload"] == nil)
        #expect(await frames.count == (webFirst ? 8 : 7))
        #expect(await frames.pages == (webFirst ? 1 : 0))
        if let reviewer {
            let run = try #require(end.runs.first { $0.id == task })
            let records = (run.hostActionHistory ?? []) + [run.hostReview].compactMap { $0 }
            try #require(records.count == 1)
            let web = records[0]
            #expect(web.requester == reviewer.id && web.reviewer == reviewer.id && web.executor == f.owner)
            #expect(web.attempt == first.owner.attemptID && web.status == .returned && web.resultDigest != nil)
            #expect(web.action.rawValue == "open_url" && end.context.calls[web.call]?.taskID == task)
        }
        let calls = end.context.calls.values.filter { $0.taskID == task }
        #expect(calls.count == (webFirst ? 8 : 7) && calls.filter { $0.purpose == .lookup }.count == (webFirst ? 5 : 6))
        #expect(calls.filter { $0.attemptID == first.owner.attemptID }.count == (webFirst ? 5 : 4))
        #expect(calls.filter { $0.attemptID == next.owner.attemptID }.count == 3)
        #expect(calls.allSatisfy { $0.dispatchedAt != nil && $0.receivedAt != nil && $0.modelID == model.id })
    }
}
#endif
