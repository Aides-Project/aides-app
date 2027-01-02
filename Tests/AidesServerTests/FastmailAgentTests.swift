#if DEBUG
import AidesCore
@testable import AidesExecution
import Foundation
import Synchronization
import Testing
@testable import AidesServer

extension FastmailTests {
    func verifyMailBoundary(_ service: AidesService, registry: ComponentRegistry, source: ComponentBinding,
                            device: UUID, account: HostAccount, delivery: ComponentDelivery, revoke: Bool) async throws {
        let connection = CloudConnection(method:.openAIKey,isEnabled:true)
        let model = ModelProfile(name:"Cloud",kind:.openAI,endpoint:"",model:"fixture",
                                 hasCredential:true,connectionID:connection.id)
        let chat = Chat(title:"Synthetic",role:.area,areaID:source.area)
        let store = service.store
        try await store.update { state in
            state.app.cloudConnections = [connection]
            state.app.models = [model]
            state.app.chats = [chat]
            state.contextRevision = state.contextRevision ?? 0
            state.revise()
        }
        let state = await store.snapshot()
        try service.host.saveAPIKey("synthetic-model-token",for:state.keyFiles(for:connection).id(for:model))
        var selected = TurnSelection(revision:state.contextRevision ?? 0)
        selected.lookup = true
        selected.approved = [source.id]
        selected.modelID = model.id
        selected.connectionID = connection.id
        selected.credentialRevision = connection.credentialRevision
        let input = NewMessage(text:"Find email and summarize?",modelID:model.id,approveCloud:true,
            cloudPreferenceRevision:nil,computerObservation:nil,attachments:nil,toolkitResourceID:nil,
            toolkitMailAccountID:nil,selection:selected)
        _ = try await service.message(in:chat.id,input:input,deviceID:device)
        let initial = try #require(try await store.claimQueuedReply())
        let task = initial.run.id
        let gateway = OperationGateway(registry:registry)
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }

        func approved(_ name: String, _ args: CJ) async throws -> (ClaimedReply, TurnSession) {
            let pin = try #require(await latest().context.requests[task])
            await #expect(throws:ApprovalWait.self) {
                try await gateway.invokeAgent(store:store,request:pin,binding:source,operation:name,input:args,
                    host:service.host,delivery:delivery,requestKey:name)
            }
            let details = try await service.operationDetails(task,device:device)
            let review = try #require(details.componentReview)
            #expect(review["summary"]?.text.contains("fixture") == true)
            let decision = OperationDecision(id:try review.identifier("operationID"),fingerprint:try review.field("digest"),
                                             sequence:try #require(details.sequence),approve:true)
            var disk = try #require(try StateStore<ServerState>.readExisting(directory:service.host.directory))
            #expect(disk.context.mail.isEmpty)
            #expect(throws:(any Error).self) { try disk.componentReview(task,device:device) }
            disk.recoverChatQueue()
            #expect(disk.runs.first?.status == .cancelled)
            _ = try await service.decide(task,input:decision,device:device)
            let claim = try #require(try await store.claimQueuedReply())
            let snapshot = await latest()
            let current = try #require(snapshot.context.requests[task])
            let context = try ChatContextPreparation.prepare(work:claim.run,model:model,snapshot:snapshot)
            var turn = try await TurnSession(current,latest:latest,work:claim.run,model:model,registry:registry,
                base:context,recovering:true,componentStore:store,componentHost:service.host,delivery:delivery)
            try await turn.continueActions(latest:latest)
            return (claim,turn)
        }
        let (_, found) = try await approved("find",.object(["keyword":.string("Agenda")]))
        var planning = found
        let lookup = try planning.plan(.lookup,model:model).input.reviewableText()
        #expect(lookup.contains("Agenda m0") && !lookup.contains("Agenda m5") && !lookup.contains("Safe message"))
        let afterSearch = await latest()
        let item = try #require(afterSearch.context.mail[task]?.evidence.values.first?["items"]?.list.first)
        let target: CJ = .object(["id":try #require(item["id"]), "version":try #require(item["version"])])
        let pin = try #require(afterSearch.context.requests[task])
        await #expect(throws:ComponentAdapterError.denied) {
            try await gateway.invokeAgent(store:store,request:pin,binding:source,operation:"extract",
                input:.object(["id":.string("forged"),"version":.string("1")]),host:service.host,delivery:delivery,
                requestKey:"forged")
        }
        let (claim, resumed) = try await approved("extract",target)
        var turn = resumed
        #expect(!turn.needsLookup)
        let plan = try turn.plan(.reply,model:model)
        let policy = DispatchPolicy(claim:claim,model:model,plan:plan,registry:registry)
        let bodies = Mutex<[String]>([])
        let client = ModelClient(exchange:{ request in
            let body = String(decoding:try #require(request.httpBody),as:UTF8.self)
            bodies.withLock { $0.append(body) }
            let json: [String:Any] = ["status":"completed","output":[["type":"message","role":"assistant",
                "content":[["type":"output_text","text":"Private derived answer"]]]],"usage":["input_tokens":12,"output_tokens":1]]
            return HTTPPayload(statusCode:200,body:try JSONSerialization.data(withJSONObject:json))
        },exchangeLines:{ _,_ in throw ModelExecutionError.unavailable })
        let modelGateway = ModelGateway(host:service.host,store:store,chatGPT:service.chatGPT,
                                        localModels:service.localModels,client:client)
        let live = await latest()
        #expect(try plan.input.reviewableText().contains("Safe message"))
        var replaced = live
        var fields = try #require(replaced.components.connections[account.id]?.objectValue)
        fields["generation"] = .id(UUID())
        replaced.components.connections[account.id] = .object(fields)
        #expect(throws:ApprovalExpired.self) { try policy.validate(replaced) }
        if revoke {
            try await store.update { state in state.retireAccount(account.id); state.revise() }
            await #expect(throws:ApprovalExpired.self) { try await modelGateway.invoke(policy) }
            #expect(bodies.withLock { $0.isEmpty })
            #expect(await latest().context.mail.isEmpty)
            return
        }
        let result = try await modelGateway.invoke(policy)
        let body = try #require(bodies.withLock { $0.first })
        #expect(body.contains("Safe message"))
        for hidden in ["tracker.example","bad()","api.fastmail.com","Agenda m0","Agenda m5","Hidden mailbox alias","synthetic-model-token"] {
            #expect(!body.contains(hidden))
        }
        let cursor = try await service.bootstrap(deviceID: device).cursor
        try await store.update { state in
            try state.completeReply(policy.claim,model:model,result:result,trace:plan.trace)
        }
        let done = await latest()
        let other = try #require(done.app.devices.first { $0.id != device }?.id)
        let marker = "Private derived answer"
        #expect(done.chatState.chats.first?.messages.last?.text != marker)
        #expect(try await service.state(deviceID: device).chats.first?.messages.last?.text != marker)
        try await ChatProjection.$enabled.withValue(true) {
            for reader in [device, other] {
                let state = try await service.state(deviceID: reader)
                let full = try await service.bootstrap(deviceID: reader)
                let delta = try await service.changes(after: cursor, deviceID: reader, timeout: .zero)
                let patch = try #require(delta.commits.flatMap(\.patches).compactMap(\.message).first { $0.id == task })
                let answer = try #require(state.chats.first?.messages.last)
                #expect(patch == answer && full.state.chats.first?.messages.last == answer)
                #expect((answer.text == marker) == (reader == device))
                #expect(answer.presentation == nil)
                if reader != device {
                    for bytes in try [AppJSON.encoder().encode(state), AppJSON.encoder().encode(full),
                                      AppJSON.encoder().encode(delta)] {
                        let wire = String(decoding: bytes, as: UTF8.self)
                        #expect(!wire.contains(marker) && !wire.contains("privateReply"))
                    }
                }
            }
        }
        #expect(done.context.summaries[task] == nil && done.context.notes[task] == nil)
        #expect(done.context.traces[task]?.restricted == true)
        let finished = try #require(done.runs.first { $0.id == claim.run.id })
        #expect(finished.status == .completed)
        var later = ContextRequest(scope:pin.scope,deviceID:pin.deviceID,taskID:UUID(),origin:UUID(),modelID:model.id,
                               connectionID:connection.id,credentialRevision:connection.credentialRevision,
                               preferenceRevision:0,cutoff:done.app.revision)
        // A temporary mail reply is visible only to its approving device.
        // No copy of that private reply was saved in the conversation.
        let stored = try #require(done.app.chats.first { $0.id == claim.chatID })
        #expect(stored.messages.last?.text != marker)
        for reader in [device, other] {
            for cloud in [false, true] {
                let turns = done.savedChatTurns(in: stored, device: reader, through: later.historyEnd, cloud: cloud)
                #expect(!turns.contains { $0.reply.id == task || $0.reply.text.contains(marker) })
            }
        }
        var selection = TurnSelection(revision:done.contextRevision ?? 0)
        selection.reference = task
        later.selection = selection
        #expect(throws:(any Error).self) { try done.selectedReference(later,local:true) }
        for snapshot in [afterSearch, live, done] {
            let bytes = try [snapshot.workspaceSnapshot()] + Array(snapshot.workspaceRows().values)
            for data in bytes {
                let text = String(decoding:data,as:UTF8.self)
                for marker in ["Agenda m0","Safe message","Private derived answer"] { #expect(!text.contains(marker)) }
            }
        }
        try await store.update { state in state.retireAccount(account.id); state.revise() }
        try await ChatProjection.$enabled.withValue(true) {
            let revoked = try await service.changes(after: cursor, deviceID: device, timeout: .zero)
            #expect(!String(decoding: try AppJSON.encoder().encode(revoked), as: UTF8.self).contains(marker))
            #expect(try await service.state(deviceID: device).chats.first?.messages.last?.text != marker)
        }
    }
}
#endif
