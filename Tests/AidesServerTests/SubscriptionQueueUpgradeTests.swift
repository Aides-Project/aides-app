#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing
import Vapor

/// Run the writer with the previous host, then the reader with the candidate.
/// Use verify-current for the control written by the current host. Reopening
/// must retain the selection policy even for a completed answer awaiting a title.
/// Never accept an arbitrary workspace path. No network or production account.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_UPGRADE_ID"] != nil))
struct SubscriptionQueueUpgradeTests {
    @Test func controlledUpgrade() async throws {
        let env = ProcessInfo.processInfo.environment
        let testID = try #require(UUID(uuidString: env["AIDES_TEST_UPGRADE_ID"] ?? ""))
        let base = URL(fileURLWithPath: "/private/tmp/aides-range-" + testID.uuidString)
        let stage = env["AIDES_TEST_UPGRADE_STAGE"]
        let writer = stage == "write"
        try #require(writer || stage == "verify" || stage == "verify-current")
        if writer {
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        let path = try base.resourceValues(forKeys: [.isDirectoryKey,.isSymbolicLinkKey])
        try #require(path.isDirectory == true && path.isSymbolicLink != true)
        for kind in ["reply","lookup","title"] {
            let data = base.appending(path: kind)
            if !writer { try #require(FileManager.default.fileExists(atPath:data.path)) }
            let host = try AidesServer.Host(environment:["AIDES_DATA_DIR": data.path, "AIDES_MODEL_CACHE_DIR": base.appending(path:"cache").path])
            let service = try await SubscriptionBudgetTests.subscriptionHost(host) { #","context_window":32768"# }
            let local = env["AIDES_TEST_UPGRADE_CASE"] == "local"
            let neutral = env["AIDES_TEST_UPGRADE_CASE"] == "neutral"
            let ask = neutral ? "Is the meeting Friday?" : local ? "只在本地模型处理下列信息。Is the meeting Friday?" :
                env["AIDES_TEST_UPGRADE_CASE"] == "except" ?
                "Share our conversation with the cloud model except for the earlier trip notes. Is the meeting Friday?" :
                "Keep the earlier travel discussion out of the request to the model. Is the meeting Friday?"
            if writer {
                let device = try await service.pair(code: host.createInvite(), name:"Fixture").deviceID
                let model = try await SubscriptionBudgetTests.authorize(service, device:device)
                let connection = try #require(model.connectionID)
                let app = try await service.enableCloudConnection(connection, deviceID:device)
                let route = try #require(ChatModelRoute(model,in:app))
                let created = try await service.createChat(.init(title:"Fixture",role:.task,projectID:nil,areaID:nil,id:nil,
                                                                  automaticallyTitle:kind == "title"),deviceID:device)
                let chat = try #require(created.chats.first?.id)
                if kind == "lookup" {
                    // A frozen search needs a real, eligible workspace target.
                    try await service.store.update { state in
                        var note = ContextNote(scope:.global, value:"Synthetic Friday meeting.")
                        note.eligible = true
                        state.context.notes[note.id] = note
                        state.revise()
                    }
                }
                let before = await service.store.snapshot()
                var selection = TurnSelection(revision:before.contextRevision ?? 0)
                selection.modelID = model.id
                selection.connectionID = connection
                selection.credentialRevision = route.credentialRevision
                selection.lookup = kind == "lookup"
                if selection.lookup { selection.approved = Array(before.context.notes.keys) }
                let msg = NewMessage(text:ask,modelID:model.id,approveCloud:true,cloudPreferenceRevision:nil,
                    computerObservation:nil,attachments:nil,toolkitResourceID:nil,toolkitMailAccountID:nil,
                    selection:kind == "lookup" ? selection : nil,expectedRoute:route)
                _ = try await service.message(in:chat,input:msg,deviceID:device)
                let queue = await service.store.snapshot()
                try #require(queue.runs.count == 1 && queue.runs.first?.status == .queued)
                if kind == "title" {
                    let work = try await service.store.claimQueuedReply()
                    let claim = try #require(work)
                    try await service.store.update { state in
                        let result = CallResult(id:UUID(),output:.init(text:"Fixed synthetic answer",inputTokens:nil,outputTokens:nil))
                        try state.reserveCall(result.id,for:claim,purpose:.reply,modelID:model.id)
                        state.context.calls[result.id]?.dispatchedAt = .now
                        var trace = ContextTrace()
                        trace.approved = true
                        trace.calls = 1
                        try state.completeReply(claim,model:model,result:result,trace:trace,history:[])
                        try #require(ChatTitleGeneration.source(for:claim,in:state) != nil)
                    }
                }
            }
            // Use the same persisted task for both host builds. No mutation
            // of a real workspace, no external callbacks or real output.
            if stage == "verify", neutral {
                try await verifyReceipt(kind, at:base, service:service)
            }
            var state = await service.store.snapshot()
            let pending = try state.claimReply()
            let run = try #require(state.runs.first)
            let model = try #require(state.replyProfile(for:run))
            let pin = try #require(state.context.requests[run.id])
            let original = try #require(state.app.chats.flatMap(\.messages).first(where: run.matches))
            try #require(original.text == ask && pin.origin == original.id)
            let registry = ComponentRegistry(workspace: host.directory)
            if stage == "verify" {
                // Do not fabricate an old row by stripping a current pin.
                let basis = try #require(pin.basis)
                let encoded = try AppJSON.encoder().encode(basis)
                let stored = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
                try #require(stored["selectionPolicy"] == nil)
                let calls = Set(state.context.calls.keys)
                let token = AttemptToken(workspaceID: try #require(state.workspaceID), taskID: run.id,
                                         attemptID: try #require(state.attemptID(for: run.id)))
                let claim = ClaimedReply(owner: token, run: run, reviewModelID: state.app.settings.reviewModelID)
                let purpose: ContextPurpose = kind == "title" ? .title : kind == "lookup" ? .lookup : .reply
                let input = kind == "title" ? ChatTitleGeneration.context(for: original) :
                    ModelContext(applicationInstructions: "Synthetic request",
                                 currentMessage: .init(role: .user, text: ask, sourceMessageID: original.id))
                let policy = DispatchPolicy(claim: claim, model: model,
                    plan: ContextPlan(purpose: purpose, input: input, trace: .init()), registry: registry)
                #expect(throws: StorageError.self) {
                    try ChatContextPreparation.prepare(work: run, model: model, snapshot: state)
                }
                do {
                    try policy.validate(state)
                    Issue.record("Unexpectedly allowed a pre-selection-policy \(kind)")
                } catch let error as ApprovalExpired {
                    #expect(error.errorDescription == "Review the message and its sources again before sending.")
                }
                #expect(Set(state.context.calls.keys) == calls && state.agentReceipts(run.id).isEmpty)
                print("upgrade-boundary \(kind) validated=true")
                continue
            }
            let claim: ClaimedReply
            let plan: ContextPlan
            if kind == "title" {
                let attempt = try #require(state.attemptID(for:run.id))
                claim = ClaimedReply(owner:.init(workspaceID:try #require(state.workspaceID),taskID:run.id,attemptID:attempt),run:run,reviewModelID:nil)
                let first = try #require(ChatTitleGeneration.source(for:claim,in:state))
                plan = ContextPlan(purpose:.title,input:ChatTitleGeneration.context(for:first),trace:.init())
            } else {
                claim = try #require(pending)
                if kind == "lookup" {
                    // One consumed call in this synthetic snapshot, never a business receipt.
                    let call = UUID()
                    try state.reserveCall(call,for:claim,purpose:.lookup,modelID:model.id)
                    state.context.calls[call]?.dispatchedAt = .now
                    let previous = CallResult(id:call,output:.init(text:"Synthetic stop", inputTokens: nil, outputTokens:nil))
                    let received = state.receive(previous, for: claim.owner)
                    try #require(received && state.consumedLookups(for:run.id) == 1)
                }
                let preparation = try ChatContextPreparation.prepare(work:run,model:model,snapshot:state)
                let frozen = state
                var turn = try await TurnSession(pin,latest:{ frozen },work:run,model:model,registry:registry,base:preparation)
                plan = try turn.plan(kind == "lookup" ? .lookup : .reply,model:model)
            }
            let policy = DispatchPolicy(claim: claim, model: model, plan: plan, registry: registry)
            try claim.validate(in: state, model: model, status: policy.status)
            try policy.validate(state)
            if writer {
                print("prior-policy \(kind) permitted=true")
            } else {
                print("current-policy \(kind) validated=true")
            }
        }
    }

    // The previous writer saved its own encoded body and ephemeral paired
    // session in the same private synthetic fixture, never in a test log.
    private func verifyReceipt(_ kind: String, at base: URL, service: AidesService) async throws {
        let raw = try Data(contentsOf: base.appending(path: kind + ".body"))
        let sender = try String(contentsOf: base.appending(path: kind + ".session"), encoding: .utf8)
        let input = try AppJSON.decoder().decode(NewMessage.self, from: raw)
        try #require(input.inputPolicyVersion == nil && input.requestID != nil)
        let peer = try await service.pair(code:service.host.createInvite(), name:"Other fixture")
        let before = await service.store.snapshot()
        let run = try #require(before.runs.first)
        let path = "/api/v1/chats/" + run.chatID.uuidString + "/"
        try #require(run.submissionID == input.requestID)
        let expected = try TaskBasis.fingerprint(input)
        try #require(run.submissionDigest == expected)
        let app = try await Application.make(.testing)
        do {
            configureRoutes(app,service:service)
            for _ in 0..<2 {
                let result = try await WorkspaceSessionTests.send(app,.POST,path+"messages",token:sender,body:raw)
                try #require(result.status == .ok)
                let display = try AppJSON.decoder().decode(AppState.self,from: #require(result.body.data))
                let chat = try #require(display.chats.first { $0.id == run.chatID })
                #expect(chat.messages.contains(where: run.matches))
            }
            let fields = try #require(JSONSerialization.jsonObject(with:raw) as? [String:Any])
            let substitutions: [(String, Any)] = [("requestID", UUID().uuidString), ("text", "Changed"),
                ("inputPolicyVersion", NSNull()), ("modelID", UUID().uuidString)]
            for (key, value) in substitutions {
                var changed = fields
                changed[key] = value
                let body = try JSONSerialization.data(withJSONObject:changed)
                let response = try await WorkspaceSessionTests.send(app,.POST,path+"messages",token:sender,body:body)
                #expect(response.status == .conflict)
            }
            let wrapped = try JSONSerialization.data(withJSONObject:["explicitInput":fields])
            let otherChat = "/api/v1/chats/" + UUID().uuidString + "/messages"
            for (url, token, body) in [(path+"messages",peer.token,raw), (otherChat,sender,raw),
                                       (path+"messages",sender,wrapped), (path+"local-reply",sender,raw),
                                       (path+"shared-checks",sender,raw), (path+"message-only",sender,raw)] {
                let refusal = try await WorkspaceSessionTests.send(app,.POST,url,token:token,body:body)
                #expect((400..<500).contains(refusal.status.code))
            }
            let after = await service.store.snapshot()
            #expect(after.app.revision == before.app.revision)
            #expect(after.runs.count == 1 && after.runs.first?.status == run.status)
            #expect(after.runs.first?.submissionDigest == expected)
            #expect(Set(before.context.calls.keys) == Set(after.context.calls.keys))
            #expect(after.agentReceipts(run.id).isEmpty)
            #expect(after.context.requests[run.id]?.basis?.selectionPolicy == nil)
            print("legacy-receipt \(kind) read-only=true")
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }
}
#endif
