#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing
import Vapor

/// Exercise the authenticated /chats and /threads routes in process.
@Suite(.enabled(if: SubagentGrant.available))
struct ComparisonDeliveryRouteTests {
    private func submission(_ state: ServerState, model: ModelProfile, id: UUID, price: Int = 3,
                            version: Int = 4) throws -> NewMessage {
        var draft = ComparisonDraft(question: "Compare the totals.",
                                    originals: ["Offer A: 5 items at 2.", "Offer B: 4 items at \(price)."], mode: .inline)
        draft.separateChecks = version == 3 || version == 5
        draft.shareAll()
        var delivery = try #require(draft.delivery)
        try #require(delivery.version == (draft.separateChecks ? 5 : 4))
        if version < 4 {
            let data = try AppJSON.encoder().encode(delivery)
            var packet = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            packet["version"] = version
            delivery = try AppJSON.decoder().decode(ComparisonDelivery.self,
                from: JSONSerialization.data(withJSONObject: packet))
        }
        let route = try #require(ChatModelRoute(model, in: state.app))
        var selection = TurnSelection(revision: try #require(state.contextRevision))
        selection.modelID = model.id
        selection.preferenceRevision = state.app.settings.preferenceRevision
        selection.subagents = true
        selection.lookup = true
        selection.delivery = delivery
        return NewMessage(text: delivery.question(for: .answer), modelID: model.id, approveCloud: false,
                          cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                          toolkitResourceID: nil, toolkitMailAccountID: nil, selection: selection,
                          expectedRoute: route, requestID: id)
    }

    @Test func dedicatedPathIsExclusiveBeforeAndAfterAnAcknowledgement() async throws {
        try await WorkspaceSessionTests.isolated { app, service in
            let sender = try await service.pair(code: service.host.createInvite(), name: "Sender")
            let model = ModelProfile(name: "Fixture", kind: .mock, endpoint: "", model: "context-fixture")
            let chat = Chat(title: "Synthetic", role: .task)
            try await service.store.update { state in
                state.app.models = [model]
                state.app.chats = [chat]
                state.revise()
            }
            let response = try await WorkspaceSessionTests.send(app, .POST, "/api/v1/context/options",
                token: sender.token, body: AppJSON.encoder().encode(OptionsRequest(chat)))
            try #require(response.status == .ok)
            let options = try AppJSON.decoder().decode(ContextOptions.self, from: #require(response.body.data))
            #expect(options.comparisonVersion == 4 && options.supportsSeparateChecks == true)
            let state = await service.store.snapshot()
            let id = UUID()
            let message = try submission(state, model: model, id: id)
            #expect(message.selection?.delivery?.version == 4)
            let payload = try AppJSON.encoder().encode(message)
            let dedicated = "comparison-v2"
            func post(_ group: String, _ action: String, _ body: Data) async throws -> HTTPStatus {
                let path = "/api/v1/\(group)/\(chat.id)/\(action)"
                return try await WorkspaceSessionTests.send(app, .POST, path, token: sender.token, body: body).status
            }
            func changed(_ edit: (inout NewMessage) -> Void) throws -> Data {
                var copy = message
                edit(&copy)
                return try AppJSON.encoder().encode(copy)
            }

            let legacy = ["shared-checks", "messages", "attachment-messages", "selected-messages", "preferred-name", "message-only"]
            let plain = try changed { $0.selection = nil }
            var json = try #require(JSONSerialization.jsonObject(with: payload) as? [String: Any])
            var fields = try #require(json["selection"] as? [String: Any])
            let mixed = try changed { $0.selection?.sharedSubagentInput = SharedSubagentInput(message.text) }
            fields["sharedSubagentInput"] = NSNull()
            json["selection"] = fields
            let nullShared = try JSONSerialization.data(withJSONObject: json)
            fields["sharedSubagentInput"] = nil
            fields["delivery"] = NSNull()
            json["selection"] = fields
            let explicitNull = try JSONSerialization.data(withJSONObject: json)
            json["selection"] = nil
            json["delivery"] = [:] as [String: String]
            let misplaced = try JSONSerialization.data(withJSONObject: json)
            for group in ["chats", "threads"] {
                for action in legacy {
                    #expect(try await post(group, action, payload) == .badRequest)
                }
                for data in [explicitNull, misplaced, mixed, nullShared] {
                    #expect(try await post(group, "shared-checks", data) == .badRequest)
                    #expect(try await post(group, "messages", data) == .badRequest)
                    #expect(try await post(group, dedicated, data) == .badRequest)
                }
                #expect(try await post(group, dedicated, plain) == .badRequest)
            }
            var unapproved = try #require(JSONSerialization.jsonObject(with: payload) as? [String: Any])
            unapproved["cloudPreferenceRevision"] = 1
            let conflicts = try [
                changed { $0.selection?.delivery = nil },
                changed { $0.selection?.subagents = nil },
                changed { $0.selection?.subagents = false },
                changed { $0.selection?.lookup = false },
                changed { $0.selection?.messageOnly = true },
                changed { $0.selection?.selectedOnly = true },
                changed { $0.selection?.approvePreference = true },
                changed { $0.selection?.approved = [UUID()] },
                changed { $0.selection?.documents = [UUID()] },
                changed { $0.selection?.reference = UUID() },
                changed { $0.selection?.skill = UUID() },
                changed { $0.selection?.record = UUID() },
                changed { $0.selection?.handoffChatID = UUID() },
                changed { $0.selection?.analysisDocuments = [UUID()] },
                changed { $0.selection?.workspaceSources = [] },
                changed { $0.requestID = nil },
                changed { $0.expectedRoute = nil },
                changed { $0.expectedApproval = UUID() },
                changed { $0.targetDevice = sender.deviceID },
                JSONSerialization.data(withJSONObject: unapproved)
            ]
            for data in conflicts { #expect(try await post("chats", dedicated, data) == .badRequest) }
            let rejected = await service.store.snapshot()
            #expect(rejected.runs.isEmpty && rejected.context.requests.isEmpty)
            #expect(rejected.app.chats.first?.messages.isEmpty == true)

            try #require(try await post("chats", dedicated, payload) == .ok)
            #expect(try await post("threads", dedicated, payload) == .ok)
            #expect(try await post("threads", "messages", payload) == .badRequest)
            #expect(try await post("chats", "messages", plain) == .conflict)
            let edited = try submission(state, model: model, id: id, price: 9)
            #expect(try await post("chats", dedicated, AppJSON.encoder().encode(edited)) == .conflict)
            let current = await service.store.snapshot()
            try #require(current.runs.count == 1 && current.app.chats.first?.messages.count == 1)
            let run = current.runs[0]
            #expect(run.submissionID == id)
            let digest = try TaskBasis.fingerprint(message)
            #expect(run.submissionDigest == digest)
            #expect(current.context.requests[run.id]?.selection?.delivery != nil)
            #expect(current.context.calls.isEmpty)
        }
    }

    /// A real selected library copy and a read-only operation should enter
    /// ordinary selection validation, then stay pinned to the same request.
    private static func installSources(_ registry: ComponentRegistry, area: UUID,
                                       in state: inout ServerState) throws -> (UUID, UUID) {
        try registry.install(LocalImport(at: ComponentTests.library), state: &state)
        let library = try #require(state.installed?.values.first { $0.manifest.id == "library" })
        let files = ComponentBinding(area: area, component: library.storageKey, kind: .connector, entry: "documents")
        try state.bind(files)
        let bytes = Data("Schedule review is on Friday.".utf8)
        let doc = LibraryDocument(binding: files.id, name: "Review.md", digest: LocalImport.digest(bytes), version: 1)
        let file = registry.file(doc.id)
        try LocalImport.makeDirectory(file.deletingLastPathComponent())
        try bytes.write(to: file)
        state.documents = [doc]

        let manifest = """
        {"id":"calendarindex","name":"Calendar Index","schemaVersion":1,"minAidesVersion":"0.7.0","version":"1.0.0",
         "connectors":[{"id":"desk","name":"Milestones","entry":"connector/desk.json"}]}
        """
        let definition = """
        {"datasets":[{"id":"schedule","version":1,"collections":[{"id":"cards","schema":{"type":"object",
         "properties":{"title":{"type":"string"}}}}]}],
         "operations":[{"id":"browse","name":"Browse","description":"List milestones",
         "input":{"type":"object","properties":{"limit":{"type":"integer"}},"required":["limit"]},
         "output":{"type":"object"},"availability":["agent"],"effects":["read"],
         "execution":{"adapter":"storage","collection":"cards","action":"list"}}]}
        """
        try registry.install(LocalImport(source: "fixture", files: [
            "component.json": Data(manifest.utf8), "connector/desk.json": Data(definition.utf8)
        ]), state: &state)
        let pack = try #require(state.installed?.values.first { $0.manifest.id == "calendarindex" })
        let desk = ComponentBinding(area: area, component: pack.storageKey, kind: .connector, entry: "desk")
        let config = try #require(pack.definition(desk))
        let schema = try #require(config["datasets"]?.list.first)
        let dataset = ComponentDataset(area: area, name: "Schedule", definition: schema, manager: pack.installation)
        state.components.areaMembers = [area: [library.storageKey, pack.storageKey]]
        state.components.datasets[dataset.id] = dataset
        try state.bind(desk)
        state.components.settings[desk.id] = .object(["dataset": .id(dataset.id), "operations": .array([.string("browse")])])
        return (doc.id, desk.id)
    }

    @Test(arguments: [false, true])
    func fullMessageApprovalStaysOnItsRoute(_ selected: Bool) async throws {
        try await WorkspaceSessionTests.isolated { app, service in
            let sender = try await service.pair(code: service.host.createInvite(), name: "Sender")
            let model = ModelProfile(name: "Fixture", kind: .mock, endpoint: "", model: "context-fixture")
            let area = Area(name: "Schedule", icon: .book, sortOrder: 0)
            let chat = Chat(title: "Synthetic", role: .task, areaID: area.id)
            let registry = ComponentRegistry(workspace: service.host.directory)
            let sources = try await service.store.update { state -> (UUID, UUID)? in
                state.app.models = [model]
                state.app.areas = [area]
                state.app.chats = [chat]
                let sources = selected ? try Self.installSources(registry, area: area.id, in: &state) : nil
                state.revise()
                return sources
            }
            let state = await service.store.snapshot()
            let route = try #require(ChatModelRoute(model, in: state.app))
            let question = "Review the schedule and identify missing milestones."
            var choice = TurnSelection(revision: try #require(state.contextRevision))
            choice.modelID = model.id
            choice.preferenceRevision = state.app.settings.preferenceRevision
            choice.lookup = true
            choice.subagents = true
            choice.sharedSubagentInput = SharedSubagentInput(question)
            if let (document, connector) = sources {
                choice.documents = [document]
                choice.approved = [document, connector]
            }
            let id = UUID()
            let message = NewMessage(text: question, modelID: model.id, approveCloud: false,
                                     cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                                     toolkitResourceID: nil, toolkitMailAccountID: nil, selection: choice,
                                     expectedRoute: route, requestID: id)
            let payload = try AppJSON.encoder().encode(message)
            let dedicated = "shared-checks"
            func post(_ group: String, _ action: String, _ body: Data) async throws -> HTTPStatus {
                let path = "/api/v1/\(group)/\(chat.id)/\(action)"
                return try await WorkspaceSessionTests.send(app, .POST, path, token: sender.token, body: body).status
            }
            func changed(_ edit: (inout NewMessage) -> Void) throws -> Data {
                var copy = message
                edit(&copy)
                return try AppJSON.encoder().encode(copy)
            }
            func wire(_ edit: (inout [String: Any], inout [String: Any]) -> Void) throws -> Data {
                var root = try #require(JSONSerialization.jsonObject(with: payload) as? [String: Any])
                var fields = try #require(root["selection"] as? [String: Any])
                edit(&root, &fields)
                root["selection"] = fields
                return try JSONSerialization.data(withJSONObject: root)
            }

            let explicitNull = try wire { _, fields in fields["sharedSubagentInput"] = NSNull() }
            let misplaced = try wire { root, fields in
                root["sharedSubagentInput"] = fields.removeValue(forKey: "sharedSubagentInput")
            }
            let other = ["messages", "attachment-messages", "selected-messages", "preferred-name",
                         "message-only", "comparison-v2"]
            for group in ["threads", "chats"] {
                for action in other {
                    #expect(try await post(group, action, payload) == .badRequest)
                    #expect(try await post(group, action, explicitNull) == .badRequest)
                    #expect(try await post(group, action, misplaced) == .badRequest)
                }
            }
            let file = ChatFileAttachment(name: "Extra.txt", text: "Outside this grant")
            let files = try JSONSerialization.jsonObject(with: AppJSON.encoder().encode([file]))
            let rejected = try [
                explicitNull, misplaced,
                wire { _, fields in fields["delivery"] = NSNull() },
                wire { root, _ in root["modelID"] = UUID().uuidString },
                wire { root, _ in root["text"] = question + " Changed." },
                wire { root, _ in root["attachments"] = files },
                changed { $0.selection = nil },
                changed { $0.selection?.sharedSubagentInput = nil },
                changed { $0.selection?.lookup = false },
                changed { $0.selection?.subagents = false },
                changed { $0.selection?.subagents = nil },
                changed { $0.selection?.modelID = UUID() },
                changed { $0.selection?.connectionID = UUID() },
                changed { $0.selection?.credentialRevision = 7 },
                changed { $0.selection?.messageOnly = true },
                changed { $0.selection?.selectedOnly = true },
                changed { $0.selection?.reference = UUID() },
                changed { $0.selection?.analysisDocuments = [UUID()] },
                changed { $0.selection?.workspaceSources = [] },
                changed { $0.expectedRoute = nil },
                changed { $0.requestID = nil },
                changed { $0.targetDevice = sender.deviceID }
            ]
            for body in rejected { #expect(try await post("threads", dedicated, body) == .badRequest) }
            let stale = try changed { $0.selection?.revision += 1 }
            #expect(try await post("chats", dedicated, stale) == .conflict)
            let empty = await service.store.snapshot()
            #expect(empty.runs.isEmpty && empty.context.requests.isEmpty)
            #expect(empty.app.chats.first?.messages.isEmpty == true)

            try #require(try await post("threads", dedicated, payload) == .ok)
            #expect(try await post("chats", dedicated, payload) == .ok)
            #expect(try await post("chats", "messages", payload) == .badRequest)
            #expect(try await post("threads", "comparison-v2", payload) == .badRequest)
            let changedBody = try changed { $0.componentLocale = "en-US" }
            #expect(try await post("chats", dedicated, changedBody) == .conflict)
            let current = await service.store.snapshot()
            try #require(current.runs.count == 1 && current.app.chats.first?.messages.count == 1)
            let run = current.runs[0]
            let digest = try TaskBasis.fingerprint(message)
            #expect(run.submissionID == id && run.submissionDigest == digest)
            let pin = try #require(current.context.requests[run.id])
            #expect(pin.selection?.sharedSubagentInput?.matches(question) == true)
            #expect(pin.selection?.delivery == nil)
            #expect(pin.selection?.documents == choice.documents)
            #expect(pin.selection?.approved == choice.approved)
            if let (document, connector) = sources {
                #expect(pin.basis?.documents[document.uuidString] != nil)
                #expect(pin.basis?.selectedConnectors == [connector])
                #expect(pin.basis?.operationGrants?[connector.uuidString] != nil)
            }
        }
    }

    enum PreviousStage: CaseIterable, Sendable {
        case queued, waiting, running, dispatched, completed
    }

    /// Only this writer emulates an earlier host. Use the actual reservation,
    /// receipt and journal writers with synthetic responses and no model.
    private func stagePrevious(_ stage: PreviousStage, service: AidesService, message: NewMessage,
                               chat: UUID, sender: UUID, model: ModelProfile) async throws -> ClaimedReply? {
        let store = service.store
        _ = try await service.message(in: chat, input: message, deviceID: sender)
        if stage == .queued { return nil }
        let claim = try #require(try await store.claimQueuedReply())
        if stage == .running { return claim }
        if stage == .waiting {
            try await store.update { state in
                try state.stopReply(claim, status: .waiting, reason: ServerState.interruptedReplyReason)
            }
            return claim
        }
        let delivery = try #require(message.selection?.delivery)
        if delivery.version == 2 {
            let proposal = #"{"spawn":[{"source":"I1","focus":"requirements"},{"source":"I2","focus":"requirements"}]}"#
            try await store.update { state in
                let result = CallResult(id: UUID(), output: .init(text: proposal, inputTokens: 12, outputTokens: 8))
                try state.reserveCall(result.id, for: claim, purpose: .lookup, modelID: model.id)
                state.context.calls[result.id]?.dispatchedAt = .now
                let received = state.receive(result, for: claim.owner)
                try #require(received)
                state.revise()
            }
        }
        let children = (1...2).map {
            SubagentProgress(id: UUID(), ordinal: $0, local: true, source: .message, sourceOrdinal: $0)
        }
        try await store.updateSubagent(claim, event: .spawn(children))
        for child in children {
            try await store.updateSubagent(claim, event: .start(child.id))
            // The new host must not need to build an obsolete model prompt
            // to reopen receipts already signed by a previous host.
            let question = delivery.question(for: child.ordinal == 1 ? .first : .second)
            let dispatch = SubagentDispatch(id: child.id, round: 1, digest: try TaskBasis.fingerprint(question))
            let quote = delivery.originals[child.ordinal - 1]
            let report = try SubagentProtocol.json(["report": CJ.string("Checked"), "quotes": CJ.array([.string(quote)])])
            try await store.update { state in
                let call = UUID()
                try state.reserveCall(call, for: claim, purpose: .lookup, modelID: model.id, subagent: dispatch)
                state.context.calls[call]?.dispatchedAt = .now
                if stage == .completed {
                    let result = CallResult(id: call, output: .init(text: report, inputTokens: 20, outputTokens: 9))
                    let received = state.receive(result, for: claim.owner)
                    try #require(received)
                }
                state.revise()
            }
            if stage == .dispatched { return claim }
            try await store.updateSubagent(claim, event: .finish(child.id, .completed))
        }
        try await store.update { state in
            let result = CallResult(id: UUID(), output: .init(text: "A costs 10 and B costs 12.", inputTokens: 30, outputTokens: 8))
            try state.reserveCall(result.id, for: claim, purpose: .reply, modelID: model.id)
            state.context.calls[result.id]?.dispatchedAt = .now
            try state.completeReply(claim, model: model, result: result, trace: ContextTrace())
        }
        return claim
    }

    @Test(arguments: [2, 3], PreviousStage.allCases)
    func earlierDeliveriesAllowOnlyMatchingReceipts(_ version: Int, _ stage: PreviousStage) async throws {
        try await WorkspaceSessionTests.isolated { app, service in
            let sender = try await service.pair(code: service.host.createInvite(), name: "Sender")
            let peer = try await service.pair(code: service.host.createInvite(), name: "Peer")
            let model = ModelProfile(name: "Fixture", kind: .mock, endpoint: "", model: "context-fixture")
            let chat = Chat(title: "Compatibility", role: .task)
            try await service.store.update { state in
                state.app.models = [model]
                state.app.chats = [chat]
                state.revise()
            }
            let initial = await service.store.snapshot()
            let id = UUID()
            let message = try submission(initial, model: model, id: id, version: version)
            let payload = try AppJSON.encoder().encode(message)
            func post(_ group: String, body: Data) async throws -> HTTPStatus {
                let path = "/api/v1/\(group)/\(chat.id)/comparison-v2"
                return try await WorkspaceSessionTests.send(app, .POST, path, token: sender.token, body: body).status
            }
            if stage == .queued {
                for group in ["chats", "threads"] { #expect(try await post(group, body: payload) == .conflict) }
                let refused = await service.store.snapshot()
                try #require(refused.runs.isEmpty && refused.context.requests.isEmpty && refused.context.calls.isEmpty)
                #expect(refused.app.chats.first?.messages.isEmpty == true)
            }
            let claim = try await SharedSubagentGrant.$allowReplay.withValue(true) {
                try await stagePrevious(stage, service: service, message: message, chat: chat.id,
                                        sender: sender.deviceID, model: model)
            }
            try #require(!SharedSubagentGrant.allowReplay)
            let prior = await service.store.snapshot()
            let run = try #require(prior.runs.first)
            let task = run.id
            let pin = try #require(prior.context.requests[task])
            try pin.validateFormat()
            #expect(pin.basisVersion == (version == 2 ? 8 : 9))
            #expect(pin.selection?.delivery?.version == version)
            #expect(!pin.hasReviewedTeamInput && !pin.permitsSubagents)
            let digest = try TaskBasis.fingerprint(message)
            #expect(run.submissionDigest == digest)
            if stage == .running {
                let current = try #require(claim)
                var probe = prior
                #expect(throws: (any Error).self) {
                    _ = try InlineComparisonStep.sessionParent(current, model: model, in: prior)
                }
                #expect(throws: (any Error).self) {
                    try probe.reserveCall(UUID(), for: current, purpose: .reply, modelID: model.id)
                }
                #expect(probe.context.calls.isEmpty)
            }
            if stage == .waiting {
                let page = try await service.taskProgress(task, after: 0, deviceID: sender.deviceID)
                let waiting = try #require(page.summary)
                try #require(waiting.status == .waiting)
                await #expect(throws: Abort.self) {
                    try await service.resumeTask(task, after: waiting.sequence, deviceID: sender.deviceID)
                }
            }
            // A lost acknowledgement returns the original task. Neither
            // version replacement nor editing an original is a valid retry.
            #expect(try await post("chats", body: payload) == .ok)
            #expect(try await post("threads", body: payload) == .ok)
            if stage == .queued {
                let other = try await WorkspaceSessionTests.send(app, .POST, "/api/v1/chats/\(chat.id)/comparison-v2",
                    token: peer.token, body: payload)
                #expect(other.status == .conflict)
                let ordinary = try await WorkspaceSessionTests.send(app, .POST, "/api/v1/chats/\(chat.id)/messages",
                    token: sender.token, body: payload)
                #expect(ordinary.status == .badRequest)
            }
            let changed = try submission(initial, model: model, id: id, price: 4, version: version)
            #expect(try await post("chats", body: AppJSON.encoder().encode(changed)) == .conflict)
            let upgraded = try submission(initial, model: model, id: id, version: version + 2)
            var relabelled = pin
            relabelled.selection?.delivery = upgraded.selection?.delivery
            #expect(throws: StorageError.self) { try relabelled.validateFormat() }
            #expect(try await post("threads", body: AppJSON.encoder().encode(upgraded)) == .conflict)
            let acknowledged = await service.store.snapshot()
            #expect(acknowledged.app.revision == prior.app.revision && acknowledged.runs.map(\.id) == [task])
            #expect(acknowledged.runs.first?.status == run.status)
            #expect(Set(acknowledged.context.calls.keys) == Set(prior.context.calls.keys))

            let reopened = try await AidesService(host: service.host)
            _ = try await reopened.message(in: chat.id, input: message, deviceID: sender.deviceID)
            let page = try await reopened.taskProgress(task, after: 0, deviceID: sender.deviceID)
            let last = try #require(page.summary)
            let restored = await reopened.store.snapshot()
            let frozen = try #require(restored.context.requests[task])
            try frozen.validateFormat()
            try restored.validateSubagentCalls()
            #expect(restored.runs.map(\.id) == [task] && restored.runs.first?.submissionDigest == run.submissionDigest)
            #expect(frozen.selection?.delivery == pin.selection?.delivery && frozen.basisVersion == pin.basisVersion)
            #expect(frozen.basis?.selectionDigest == pin.basis?.selectionDigest)
            #expect(!frozen.hasReviewedTeamInput && !frozen.permitsSubagents)
            #expect(Set(restored.context.calls.keys) == Set(prior.context.calls.keys))
            #expect(restored.app.metrics.requests == prior.app.metrics.requests)
            #expect(restored.app.metrics.inputTokens == prior.app.metrics.inputTokens)
            #expect(restored.app.metrics.outputTokens == prior.app.metrics.outputTokens)
            for (key, old) in prior.context.calls {
                let saved = try #require(restored.context.calls[key])
                #expect(saved.dispatchedAt != nil && saved.attemptID == old.attemptID)
                #expect(saved.subagentSeal == old.subagentSeal && saved.inlineResultDigest == old.inlineResultDigest)
                #expect(saved.inputTokens == old.inputTokens && saved.outputTokens == old.outputTokens)
                #expect((saved.receivedAt == nil) == (old.receivedAt == nil))
            }
            let texts = restored.app.chats.first?.messages.map(\.text)
            if stage == .completed {
                #expect(last.status == .completed && last.subagents?.map(\.stage) == [.completed, .completed])
                #expect(texts == [message.text, "A costs 10 and B costs 12."])
                #expect(restored.context.calls.count == (version == 2 ? 4 : 3))
            } else {
                #expect(last.status == .failed && restored.runs.first?.summary().error == RunSummary.reselectForNewMessage)
                #expect(texts == [message.text])
                if stage == .dispatched {
                    #expect(last.subagents?.map(\.stage) == [.cancelled, .cancelled])
                    #expect(restored.context.calls.count == (version == 2 ? 2 : 1))
                } else { #expect(restored.context.calls.isEmpty) }
            }
            await #expect(throws: Abort.self) {
                try await reopened.resumeTask(task, after: last.sequence, deviceID: sender.deviceID)
            }
            #expect(try await reopened.store.claimQueuedReply() == nil)
        }
    }
}
#endif
