#if DEBUG
import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

private final class WorkflowBundle {}

/// Script only the model's reply, extracting opaque operation handles anew
/// from each real lookup. Use the same dispatch, quotas and receipts as a chat.
struct MailPlan {
    let box: FastmailTests.Inbox
    let model: ModelProfile
    var service: AidesService
    var store: StateStore<ServerState> { service.store }
    var latest: @Sendable () async -> ServerState { { await store.snapshot() } }
    var registry: ComponentRegistry { ComponentRegistry(workspace:service.host.directory) }
    var models: ModelGateway {
        ModelGateway(host:service.host,store:store,chatGPT:service.chatGPT,localModels:service.localModels,
                     client:ModelClient(exchange:{ _ in throw ModelExecutionError.unavailable },
                                        exchangeLines:{ _,_ in throw ModelExecutionError.unavailable }))
    }
    var delivery: ComponentDelivery {
        var value = box.delivery
        value.testRunnerURL = Bundle(for:WorkflowBundle.self).bundleURL.deletingLastPathComponent()
            .appending(path:"AidesComponentRunner")
        return value
    }

    init(_ box: FastmailTests.Inbox) async throws {
        self.box = box
        service = box.service
        let model = ModelProfile(name:"Local",kind:.mock,endpoint:"",model:"context-fixture")
        self.model = model
        try await box.service.store.update { state in
            state.app.models = [model]
            state.revise()
        }
    }

    func begin(_ message: String, bindings:[UUID], document:LibraryDocument? = nil) async throws -> ClaimedReply {
        let chat = Chat(title:"Synthetic",role:.task,areaID:box.source.area)
        try await store.update { $0.app.chats.append(chat) }
        var choice = TurnSelection(revision:await store.snapshot().contextRevision ?? 0)
        choice.lookup = true
        choice.modelID = model.id
        choice.approved = bindings
        if let document { choice.documents = [document.id] }
        let input = NewMessage(text:message,modelID:model.id,approveCloud:false,cloudPreferenceRevision:nil,
            computerObservation:nil,attachments:nil,toolkitResourceID:nil,toolkitMailAccountID:nil,selection:choice)
        _ = try await service.message(in:chat.id,input:input,deviceID:box.device)
        return try #require(try await store.claimQueuedReply())
    }

    func session(_ claim: ClaimedReply) async throws -> TurnSession {
        let state = await latest()
        let request = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work:claim.run,model:model,snapshot:state)
        let resume = !state.agentReceipts(claim.run.id).isEmpty
        var turn = try await TurnSession(request,latest:latest,work:claim.run,model:model,registry:registry,
            base:base,recovering:resume,componentStore:store,componentHost:service.host,delivery:delivery)
        if resume { try await turn.continueActions(latest:latest) }
        return turn
    }

    func lookup(_ claim:ClaimedReply, turn:inout TurnSession) async throws -> String {
        let plan = try turn.plan(.lookup,model:model)
        let policy = DispatchPolicy(claim:claim,model:model,plan:plan,registry:registry)
        let response = try await models.invoke(policy)
        try await models.account(response,owner:claim.owner)
        try policy.validate(await latest())
        let prompt = try plan.input.reviewableText()
        for marker in ["sample.txt","Bearer fixture","api.fastmail.com","hidden@example.net",registry.workspace.path] {
            #expect(!prompt.contains(marker))
        }
        // Select only the operation line, before ModelContext escapes newlines
        // inside the JSON envelope. A receipt can mention the same title.
        return try #require(plan.input.blocks.first { $0.kind == .progress && $0.label.hasPrefix("Lookup ") }?.text)
    }

    func command(_ prompt:String, title:String, input:CJ) throws -> String {
        let lines = prompt.components(separatedBy:"\n").filter { $0.hasPrefix("o") && $0.contains(" · "+title+" [") }
        try #require(lines.count == 1)
        let range = try #require(lines[0].range(of:"o[0-9]+-[0-9A-Fa-f]{8}",options:.regularExpression))
        let request = CJ.object(["op":.string("invoke_operation"),"handle":.string(String(lines[0][range])),"input":input])
        return String(decoding:try JSONEncoder().encode(CJ.object(["requests":.array([request])])),as:UTF8.self)
    }

    func review(_ claim:ClaimedReply, operation:String, dataset:UUID? = nil, allow:Bool) async throws -> OperationDecision {
        let task = claim.run.id
        let details = try await service.operationDetails(task,device:box.device)
        let row = try #require(details.componentReview)
        try #require(row["review"]?["operation"] == .string(operation))
        if let dataset {
            try #require(row["review"]?["target"]?.text.contains(dataset.uuidString) == true)
            #expect(row["review"]?["arguments"]?.text.contains("Cobalt") == true)
            #expect(row["review"]?["account"] == .string(""))
        }
        let vote = OperationDecision(id:try row.identifier("operationID"),fingerprint:try row.field("digest"),
            sequence:try #require(details.sequence),approve:allow)
        let summary = try await service.operationDetails(task,device:box.other,explicitReview:false)
        #expect(summary.componentReview == nil && summary.originDevice == box.device)
        let stale = OperationDecision(id:vote.id,fingerprint:"changed",sequence:vote.sequence,approve:true)
        await #expect(throws:(any Error).self) { try await service.decide(task,input:stale,device:box.device) }
        return vote
    }

    func decide(_ claim:ClaimedReply, vote:OperationDecision) async throws {
        let proposal = try await service.operationDetails(claim.run.id,device:box.device)
        try await decideFromPeer(service,task:claim.run.id,proposal:proposal,decision:vote,origin:box.device,peer:box.other)
    }

    func finish(_ claim:ClaimedReply, turn:inout TurnSession) async throws -> String {
        let plan = try turn.plan(.reply,model:model)
        let policy = DispatchPolicy(claim:claim,model:model,plan:plan,registry:registry)
        let response = try await models.invoke(policy)
        try await store.update { state in
            try policy.validate(state,verifyFiles:false)
            try state.completeReply(claim,model:model,result:response,trace:plan.trace)
        }
        return try plan.input.reviewableText()
    }

    func find() async throws {
        let claim = try await begin("Find email about Agenda and ask me to choose the attachment.",bindings:[box.source.id])
        var turn = try await session(claim)
        let prompt = try await lookup(claim,turn:&turn)
        #expect(turn.catalog.operations.map(\.id) == ["find"])
        let find = try command(prompt,title:"Find matching email",input:.object(["keyword":.string("Agenda")]))
        await #expect(throws:ApprovalWait.self) { try await turn.evaluate(find,latest:latest) }
        let decision = try await review(claim,operation:"find",allow:true)
        try await decide(claim,vote:decision)
        let resumed = try #require(try await store.claimQueuedReply())
        var found = try await session(resumed)
        try #require(found.mailSources == [box.source.id])
        let turnRequest = found.request
        await #expect(throws:(any Error).self) {
            try await OperationGateway(registry:registry).invokeAgent(store:store,request:turnRequest,
                binding:box.source,operation:"attachments",input:.object([:]),host:service.host,delivery:delivery)
        }
        let approved = try await finish(resumed,turn:&found)
        #expect(approved.contains("a@example.net"))
        #expect(!approved.contains("invoice.pdf") && !approved.contains("sample.txt"))
        #expect(await latest().context.traces[claim.run.id]?.restricted == true)
    }
}

extension MailPlan {
    func readSelection(_ copy:LibraryDocument) async throws {
        let state = await latest()
        let library = try #require(state.bindings?.first { $0.kind == .connector && $0.entry == "documents" })
        let claim = try await begin("Look up the Cobalt invoice in Library.",bindings:[library.id])
        var turn = try await session(claim)
        let prompt = try await lookup(claim,turn:&turn)
        #expect(!turn.catalog.operations.contains { $0.binding.id == box.source.id })
        let search = try command(prompt,title:"Find passages",input:.object(["query":.string("Cobalt")]))
        let result = try await turn.evaluate(search,latest:latest)
        try #require(result.verified > 0)
        let reply = try await finish(claim,turn:&turn)
        #expect(reply.contains(copy.id.uuidString))
        #expect(reply.contains("Cobalt invoice 87") && reply.contains("42.30"))
        #expect(!reply.contains("a@example.net"))
    }
}
#endif
