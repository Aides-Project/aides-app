#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct FileHandoffTests {
    /// Same host profiles, resource and operation shapes as the Files component.
    private var files: LocalImport {
        let manifest = #"""
        {"id":"files","name":"Files","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
         "connectors":[{"id":"files","name":"Files","entry":"connector/files.json"}],
         "views":[{"id":"panel","name":"Panel","entry":"views/panel.json","requires":["connector:files"]}]}
        """#
        let connector = #"""
        {"resources":[{"id":"source","type":"directory"}],"operations":[
         {"id":"files","name":"List","effects":["read"],"availability":["agent","view"],
          "resources":["source"],"input":{"type":"object","additionalProperties":true},
          "output":{"type":"object","additionalProperties":true},
          "execution":{"adapter":"host","capability":"file","action":"list","version":1}},
         {"id":"plan","name":"Plan","effects":["read"],"availability":["agent","view"],
          "resources":["source"],"input":{"type":"object","additionalProperties":true},
          "output":{"type":"object","additionalProperties":true},
          "execution":{"adapter":"host","capability":"file","action":"read","version":1,"profile":{"id":"plan"}}},
         {"id":"move","name":"Move","effects":["update"],"availability":["agent","view"],
          "resources":["source"],"input":{"type":"object","additionalProperties":true},
          "output":{"type":"object","additionalProperties":true},
          "execution":{"adapter":"host","capability":"file","action":"move","version":1}}
        ]}
        """#
        let page = #"""
        {"title":"Panel","dataSources":[{"id":"rows","operation":"files"},{"id":"check","operation":"plan"}],
         "actions":[{"id":"apply","operation":"move"}],"layout":[{"type":"text","text":"Files"}]}
        """#
        return LocalImport(source: "fixture", files: ["component.json": Data(manifest.utf8),
            "connector/files.json": Data(connector.utf8), "views/panel.json": Data(page.utf8)])
    }

    @Test(arguments: ["approve", "selected", "pageShift", "pageReplacement", "reject", "collision", "replace", "revoke", "approver",
                      "expire", "tamper", "unknown", "differentRoot", "readOnly", "wrongDevice", "restart"])
    func owningChatRenamesExactlyOneOriginal(_ mode: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service, store = service.store
        let registry = ComponentRegistry(workspace: service.host.directory, testImports: true)
        let owner = Area(name: "Receipts", icon: .book, sortOrder: 1)
        let source = f.root.appending(path: "Source")
        let other = f.root.appending(path: "Elsewhere")
        for dir in [source, other, registry.data] { try LocalImport.makeDirectory(dir) }
        let before = source.appending(path: "Voucher.txt"), after = source.appending(path: "Filed.txt")
        let bytes = Data("private fixture contents".utf8)
        try bytes.write(to: before)
        let pack: LocalImport
        let page: String
        if let zip = ProcessInfo.processInfo.environment["AIDES_CHAT_FILES_ZIP"] {
            pack = try ComponentArchive.unpack(Data(contentsOf: URL(fileURLWithPath: zip)))
            page = "organizer"
        } else {
            pack = files
            page = "panel"
        }
        let binding = try await store.update { state -> UUID in
            var board = DeviceBoard()
            board.host = f.owner
            board.profiles = [DeviceProfile(f.owner, alias: "Synthetic Mac")]
            state.devices = board
            state.app.areas.append(owner)
            state.app.settings.defaultModelID = f.model.id
            state.contextRevision = 0
            try registry.install(pack, state: &state)
            let key = try #require(state.installed?.keys.first)
            state.components.areaMembers = [owner.id: [key]]
            func token(_ dir: URL, actions: Set<String>) throws -> CJ {
                let grant = ComponentFileGrant(pin: try ComponentFilePin.choose(dir, directory: true),
                    actions: actions, resource: "source", installation: key, area: owner.id, entry: "files", binding: nil)
                let id = UUID()
                try JSONEncoder().encode(grant).write(to: registry.data.appending(path: id.uuidString + ".file-grant"))
                return .id(id)
            }
            let grants: CJ = .object([
                "source": try token(source, actions: mode == "readOnly" ? ["list","read"] : ["list","read","move"]),
                "output": try token(mode == "differentRoot" ? other : source, actions: ["create"])])
            try state.saveBinding(.object(["installation": .string(key), "area": .id(owner.id), "kind": .string("connector"),
                "entry": .string("files"), "resources": .array([.string("source")]), "fileTokens": grants,
                "operations": .array(["files","plan","move"].map(CJ.string))]), registry: registry)
            let id = try #require(state.bindings?.last?.id)
            try state.saveBinding(.object(["installation": .string(key), "area": .id(owner.id), "kind": .string("view"),
                "entry": .string(page), "connector": .id(id)]), registry: registry)
            state.revise()
            return id
        }
        let approver = try await service.pair(code: service.host.createInvite(), name: "Reviewer").deviceID
        let approved = mode == "approve" || mode == "selected" || mode == "pageShift"
        let state = await store.snapshot()
        let draft = OptionsRequest(f.chat)
        let query = WorkspaceSearchRequest(workspace: try #require(state.workspaceID), draft: draft,
            query: "Voucher.txt", area: owner.id, kind: .file)
        let operations = OperationGateway(registry: registry)
        let matches = try await operations.searchWorkspace(query, caller: .page(device: f.peer, draft: draft),
                                                          in: state, host: service.host, store: store)
        let signed = try #require(matches.hits.first?.source)
        var selection = TurnSelection.legacyLookup(f.model, in: state)
        // Keep the prior stored-record defenses for grants that cannot
        // even enter the new form. Also test their refusal at admission.
        let supported = !["wrongDevice", "readOnly", "differentRoot"].contains(mode)
        if supported {
            selection.workspaceSources = [signed]
            selection.areaChange = .rename(name: "Filed.txt")
        }
        let route = try #require(ChatModelRoute(f.model, in: state.app))
        let text = mode == "approve" ? "把Receipts领域的文件Voucher.txt重命名为Filed.txt" :
            "Rename Receipts file Voucher.txt to Filed.txt"
        let message = NewMessage(text: text, modelID: f.model.id, approveCloud: false, cloudPreferenceRevision: nil,
            computerObservation: nil, attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil,
            selection: selection, targetDevice: mode == "wrongDevice" ? f.peer : nil,
            expectedRoute: route, requestID: UUID())
        if !supported {
            var denied = message
            denied.selection?.workspaceSources = [signed]
            denied.selection?.areaChange = .rename(name: "Filed.txt")
            let invalid = denied
            await #expect(throws: (any Error).self) {
                _ = try await service.message(in: f.chat.id, input: invalid, deviceID: f.peer, areaChangeRoute: true)
            }
            #expect(await store.snapshot().handoffs == nil)
        }
        _ = try await service.message(in: f.chat.id, input: message, deviceID: f.peer, areaChangeRoute: supported)
        let gateway = ModelGateway(host: service.host, store: store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: .init())
        let origin = try #require(try await store.claimQueuedReply())
        let pendingSource = await store.snapshot()
        let action = AreaHandoffAction.rename(nameDigest: try TaskBasis.fingerprint("Filed.txt"))
        if mode == "wrongDevice" {
            #expect(throws: (any Error).self) {
                try operations.legacyProposal(claim: origin, in: pendingSource, source: signed, action: action)
            }
            #expect(pendingSource.handoffs == nil && pendingSource.agentReceipts(origin.run.id).isEmpty)
            #expect(try Data(contentsOf: before) == bytes)
            return
        }
        let proposal = try operations.legacyProposal(claim: origin, in: pendingSource, source: signed, action: action)
        // Neither a literal name nor a form on the source task can stand
        // in for the destination's private per-session argument.
        #expect(throws: (any Error).self) { try proposal.renameDestination(in: pendingSource) }
        if supported {
            try await operations.deliverAreaChange(origin, model: f.model, store: store)
        } else {
            _ = try await operations.deliverHandoff(proposal, claim: origin, store: store, renameTo: "Filed.txt")
        }
        let delivered = await store.snapshot()
        #expect(delivered.agentReceipts(origin.run.id).isEmpty)
        #expect(try Data(contentsOf: before) == bytes)
        let handoff = try #require(delivered.handoffs?.records.values.first)
        let task = handoff.targetTaskID
        #expect(handoff.sourceTaskID == origin.run.id && handoff.targetAreaID == owner.id)
        #expect(handoff.targetChatID != f.chat.id)
        let target = try #require(try await store.claimQueuedReply())
        #expect(target.run.id == task)
        let first = try await AreaHandoffExecution.run(target, gateway: gateway, registry: registry)
        if ["differentRoot", "readOnly"].contains(mode) {
            #expect(first == .failed)
            #expect(await store.snapshot().agentReceipts(task).isEmpty)
            #expect(try Data(contentsOf: before) == bytes)
            #expect(try FileManager.default.contentsOfDirectory(atPath: other.path).isEmpty)
            return
        }
        try #require(first == .waiting)
        let pending = await store.snapshot()
        #expect(pending.handoff(forTargetTask: task)?.status == .awaitingApproval)
        let request = try #require(pending.chatState(for: approver).chats.flatMap(\.messages)
            .first { $0.id == handoff.targetMessageID })
        #expect(request.handoff?.status == .awaitingApproval && request.handoff?.action == .rename)
        let projected = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
        #expect(!projected.contains("Voucher.txt") && !projected.contains("Filed.txt"))
        #expect(try Data(contentsOf: before) == bytes)
        #expect(!FileManager.default.fileExists(atPath: after.path))
        if mode == "restart" {
            var restored = try #require(try StateStore<ServerState>.readExisting(directory: service.host.directory))
            #expect(restored.interruptedFileHandoffs.contains(task))
            restored.recoverChatQueue()
            #expect(restored.handoff(forTargetTask: task)?.status == .cancelled)
            #expect(try restored.claimReply() == nil)
            #expect(try Data(contentsOf: before) == bytes)
            #expect(!FileManager.default.fileExists(atPath: after.path))
            return
        }
        let rows = pending.agentReceipts(task)
        try #require(rows.count == 1)
        let stored = String(decoding: try JSONEncoder.sortedComponent(rows[0].1), as: UTF8.self)
        let details = try await service.operationDetails(task, device: approver)
        let review = try #require(details.componentReview)
        let visible = try review.field("summary")
        #expect(visible.contains("Voucher.txt") && visible.contains("Filed.txt"))
        #expect(details.originDevice == f.peer && details.executionDevice == f.owner)
        for secret in [source.path, "handle", "private fixture contents"] {
            #expect(!visible.contains(secret) && !stored.contains(secret))
        }
        #expect(!stored.contains("Voucher.txt") && !stored.contains("Filed.txt"))
        let vote = OperationDecision(id: try review.identifier("operationID"), fingerprint: try review.field("digest"),
                                     sequence: try #require(details.sequence), approve: mode != "reject")
        _ = try await service.decide(task, input: vote, device: approver)
        await #expect(throws: (any Error).self) { try await service.decide(task, input: vote, device: f.peer) }
        if mode != "reject" {
            let resume = try #require(try await store.claimQueuedReply())
            #expect(resume.run.id == task && resume.owner != target.owner)
            if mode == "pageShift" || mode == "pageReplacement" {
                // The approved identity moves past page four. The existing
                // approval must never transfer to a replacement by name.
                for i in 1...400 { try Data().write(to: source.appending(path: "Earlier-\(i).txt")) }
            }
            if mode == "replace" || mode == "pageReplacement" { try bytes.write(to: before, options: .atomic) }
            if mode == "collision" { try Data("keep".utf8).write(to: after) }
            try await store.update { state in
                switch mode {
                case "revoke": state.components.settings[binding] = nil
                case "approver": state.app.devices.removeAll { $0.id == approver }
                case "expire","tamper","unknown":
                    var fields = try #require(state.components.receipts[vote.id]?.objectValue)
                    if mode == "expire" { fields["timestamp"] = .int(1) }
                    if mode == "unknown" { fields["status"] = .string("dispatching") }
                    if mode == "tamper" {
                        var payload = try #require(fields["payload"]?.objectValue)
                        payload["input"] = .object(["name": .string("substituted.txt")])
                        fields["payload"] = .object(payload)
                        fields["digest"] = .string(try TaskBasis.fingerprint(CJ.object(payload)))
                    }
                    state.components.receipts[vote.id] = .object(fields)
                default: break
                }
                state.revise()
            }
            let result = try await AreaHandoffExecution.run(resume, gateway: gateway, registry: registry)
            #expect(result == (approved ? .completed : .failed))
        }
        let final = await store.snapshot()
        if mode == "pageShift" || mode == "pageReplacement" {
            let siblings = try FileManager.default.contentsOfDirectory(atPath: source.path)
            #expect(siblings.filter { $0.hasPrefix("Earlier-") }.count == 400)
        }
        #expect(final.agentReceipts(task).count == 1 && final.agentReceipts(origin.run.id).isEmpty)
        #expect(final.context.calls.isEmpty && final.handoffs?.records.count == 1)
        let outcome = final.handoff(forTargetTask: task)
        if approved {
            #expect(outcome?.status == .completed && outcome?.receipt == vote.id)
            #expect(final.components.receipts[vote.id]?["status"] == .string("ok"))
            #expect(final.components.receipts[vote.id]?["approver"]?.uuid == approver)
            #expect(final.handoffDisplays(for: f.peer)[handoff.sourceTaskID]?.notice.status == .completed)
            #expect(final.handoffDisplays(for: approver)[handoff.targetMessageID]?.notice.action == .rename)
            #expect(try Data(contentsOf: after) == bytes)
            #expect(!FileManager.default.fileExists(atPath: before.path))
        } else {
            #expect(outcome?.status != .completed)
            if mode == "unknown" { #expect(outcome?.status == .unknown) }
            #expect(try Data(contentsOf: before) == bytes)
            if mode == "collision" { #expect(try Data(contentsOf: after) == Data("keep".utf8)) }
            else { #expect(!FileManager.default.fileExists(atPath: after.path)) }
        }
        #expect(try await store.claimQueuedReply() == nil)
    }
}
#endif
