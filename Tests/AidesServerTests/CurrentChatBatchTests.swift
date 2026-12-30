#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

/// A second paired device acts between the two reads of the first pair.
/// Drive the normal v13 submission and scheduler, including the call ledger.
struct CurrentChatBatchTests {
    @Test func analysisMatchesBytesAndNeverTransfersToAnotherInput() {
        let question = "What did we choose for the café?"
        let analysis = ChatBrowseAccess.CheckedText(question)
        #expect(analysis.matches(question))
        #expect(!analysis.matches(question.decomposedStringWithCanonicalMapping))
        let restricted = "Use only this message. " + question
        let veto = "Do not read previous chats. " + question
        // Explicit message-only belongs to the submission barrier. The
        // narrower reader predicate must also match its own uncached value.
        let uncached = ChatBrowseAccess.CheckedText.permitsReading(restricted)
        #expect(!ChatBrowseAccess.allows(restricted))
        ChatBrowseAccess.CheckedText.$current.withValue(analysis) {
            #expect(ChatBrowseAccess.allows(question))
            #expect(ChatBrowseAccess.CheckedText.permitsReading(question))
            #expect(!ChatBrowseAccess.allows(restricted))
            #expect(ChatBrowseAccess.CheckedText.permitsReading(restricted) == uncached)
            #expect(!ChatBrowseAccess.allows(veto))
            #expect(!ChatBrowseAccess.CheckedText.permitsReading("只在本机处理，不允许发给云模型。"))
        }
        #expect(ChatBrowseAccess.CheckedText.current == nil)
    }

    enum Change: CaseIterable, Sendable {
        case unchanged, revoke, revokeAndRestore, cancel
    }

    @Test(arguments: Change.allCases)
    func rechecksBeforeReadingTheOtherSpeaker(_ change: Change) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try AidesServer.Host(environment: ["AIDES_DATA_DIR": root.appending(path: "data").path,
            "AIDES_MODEL_CACHE_DIR": root.appending(path: "models").path], deviceDescription: .init(family: .mini))
        let service = try await SubscriptionBudgetTests.subscriptionHost(host) { #","context_window":16384"# }
        let owner = try await service.pair(code: host.createInvite(), name: "Fixture").deviceID
        let peer = try await service.pair(code: host.createInvite(), name: "Peer").deviceID
        let workspace = try #require(await service.store.snapshot().workspaceID)
        var register = DeviceCall(.register, workspace: workspace)
        register.profile = .init(owner, alias: "Fixture", enabled: false, description: host.deviceDescription)
        register.localProof = try host.createDesktopProof(workspace: workspace, device: owner)
        _ = try await service.deviceCall(register, device: owner)
        let model = try await SubscriptionBudgetTests.authorize(service, device: owner)
        let connection = try #require(model.connectionID)
        let app = try await service.enableCloudConnection(connection, deviceID: owner)
        let route = try #require(ChatModelRoute(model, in: app))
        let created = try await service.createChat(
            .init(title: "Bags", role: .task, projectID: nil, areaID: nil, id: nil), deviceID: owner)
        let id = try #require(created.chats.first?.id)
        let turns = [["青穗的提袋用靛蓝，编号 JG37。", "Noted indigo, code YH83."]] +
            (2...18).map { ["What goes on shelf \($0)?", "Spare labels, box MZ\($0)."] }
        try await SubscriptionHistoryReplayTests.seed(turns, in: service, chat: id, owner: owner,
                                                      route: route, model: model)
        let state = await service.store.snapshot()
        let chat = try #require(state.app.chats.first { $0.id == id })
        let ids = chat.messages.map(\.id)
        try #require(ids.count == 36)
        let approved = try #require(ChatBrowseSelection(chat: chat, firstUser: ids[0], lastReply: ids[35], in: state.app))
        let offer = try #require(state.agentToolOffer(for: owner))
        var selection = TurnSelection(revision: state.contextRevision ?? 0)
        selection.lookup = true
        selection.modelID = model.id
        selection.connectionID = connection
        selection.credentialRevision = route.credentialRevision
        selection.chatBrowse = ChatBrowseGrant(offer: offer, chats: [approved])
        var input = NewMessage(text: "What color did I choose for the bags?", modelID: model.id,
            approveCloud: true, cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, selection: selection, expectedRoute: route, requestID: UUID())
        input.agentToolProof = try host.createDesktopProof(workspace: workspace, device: owner)
        _ = try await service.message(in: id, input: input, deviceID: owner, browseRoute: true)
        let claim = try #require(try await service.store.claimQueuedReply())
        let task = claim.run.id
        let pin = try #require(await service.store.snapshot().context.requests[task])
        try #require(pin.basisVersion == 13 && pin.selection?.chatBrowse == selection.chatBrowse)

        let audit = ReadAudit(ComponentRegistry(workspace: host.directory))
        var observed = audit.registry
        let record = observed.onOperation
        observed.onOperation = { event in
            if event.action == "read_workspace" { #expect(CurrentChatPositions.current == nil) }
            record?(event)
        }
        let observedRegistry = observed
        let reached = Mutex<[UUID]>([])
        let beforeSide: @Sendable (UUID) async throws -> Void = { source in
            reached.withLock { $0.append(source) }
            guard source == ids[1] else { return }
            let reads = audit.recorded.filter { $0.action == "read_workspace" && $0.outcome == .completed }
            try #require(reads.compactMap(\.target) == [ids[0]])
            switch change {
            case .unchanged: break
            case .revoke, .revokeAndRestore:
                // Two committed edits. A restored source is eligible for a
                // new request, but never for this request's earlier cutoff.
                try await service.store.update { live in
                    try live.editMemory(.init(live.memorySettings.revision, .exclude(ids[0], true)), device: peer)
                }
                if change == .revokeAndRestore {
                    try await service.store.update { live in
                        try live.editMemory(.init(live.memorySettings.revision, .exclude(ids[0], false)), device: peer)
                    }
                }
            case .cancel:
                _ = try await service.cancelTask(task, deviceID: peer)
            }
        }

        let answer = "Indigo [R1]."
        let bodies = Mutex<[String]>([])
        let client = ModelClient(exchange: { _ in throw ProbeFailure.payload }, exchangeLines: { request, receive in
            let data = try #require(request.httpBody)
            let step = bodies.withLock { $0.append(String(decoding: data, as: UTF8.self)); return $0.count - 1 }
            guard step <= 1 else { throw ProbeFailure.payload }
            let text = step == 0 ? #"{"action":"all"}"# : answer
            let response: [String: Any] = ["status": "completed",
                "output": [["type": "message", "role": "assistant", "status": "completed",
                            "content": [["type": "output_text", "text": text]]]],
                "usage": ["input_tokens": 27, "output_tokens": 4]]
            var event = Data("data: ".utf8)
            event.append(try JSONSerialization.data(withJSONObject: ["type": "response.completed", "response": response]))
            try await receive(event)
            return event.count
        })
        let gateway = ModelGateway(host: host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: client)
        let status = await ChatReader.$beforeReadingSide.withValue(beforeSide) {
            await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                               registry: observedRegistry, useLoop: true).run()
        }
        let end = await service.store.snapshot()
        let sent = bodies.withLock { $0 }
        let records = end.context.calls.values.filter { $0.taskID == task }
        let reads = audit.recorded.filter { $0.action == "read_workspace" }
        let normal = change == .unchanged
        let attempted = reached.withLock { $0 }
        #expect(attempted == (normal ? ids : Array(ids.prefix(2))))
        #expect(reads.count == (normal ? 36 : 1))
        #expect(reads.allSatisfy { $0.outcome == .completed && $0.scope.run == task && $0.scope.attempt == pin.attemptID })
        #expect(reads.compactMap(\.target) == (normal ? ids : [ids[0]]))
        try #require(sent.count == (normal ? 2 : 1))
        #expect(!sent[0].contains("JG37") && !sent[0].contains("YH83") && !sent[0].contains("MZ18"))
        #expect(records.count == sent.count && end.consumedLookups(for: task) == 1)
        #expect(records.allSatisfy { $0.dispatchedAt != nil && $0.receivedAt != nil && $0.inputTokens == 27 && $0.outputTokens == 4 })
        let message = end.app.chats.first { $0.id == id }?.messages.first { $0.id == task }
        if normal {
            #expect(status == .completed && message?.text == answer)
            #expect(sent[1].contains("JG37") && sent[1].contains("YH83") && sent[1].contains("MZ18"))
            let trace = try #require(end.context.traces[task])
            #expect(trace.sources.map(\.location.id) == ids)
            #expect(trace.restricted && trace.approved && trace.calls == 2 && trace.inputTokens == 54)
        } else {
            #expect(status != .completed && message == nil)
            #expect(records.allSatisfy { $0.purpose == .lookup })
            if change == .cancel {
                #expect(end.runs.first { $0.id == task }?.status == .cancelled)
            } else {
                #expect(!end.includesOriginal(ids[0], through: pin.cutoff))
                #expect(end.includesOriginal(ids[0], through: end.app.revision) == (change == .revokeAndRestore))
            }
        }
    }
}
#endif
