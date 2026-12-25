#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct DriveMCPIntegrationTests {
    @Test(arguments:["extract","refuse","revoke","rate","quota","details","changed","restricted","picker-same","picker-other"])
    func privateTurn(_ mode: String) async throws {
        #expect(GoogleDriveAgentService.routes.isEmpty)
        let registration = try DriveAgentRegistrationTests.registration(
            limit:mode == "quota" ? 2 : 64, picker:mode.hasPrefix("picker-"))
        let catalog = TrustedOAuth.Catalog(testing:[.init(service:.googledriveagent,registration:registration)],
                                           production:[])
        let review = try #require(GoogleDriveAgentReview.approved(catalog.registration(.googledriveagent,in:.testing)))
        try await GmailMCPTests().loopback { peer in
            try peer.scenario(mode)
            try await GoogleDriveAgentReview.$installed.withValue(review) {
                try await OAuthCoordinator.$current.withValue(.init(transport:peer.transport)) {
                    try await exercise(peer, mode:mode)
                }
            }
        }
    }

    private func exercise(_ peer: GmailMCPTests.Peer, mode: String) async throws {
        let fixture = try await AccountFixture(peer.root.appending(path:"workspace"))
        let service = fixture.service, store = service.store
        let owner = fixture.owner, remote = fixture.remote, area = fixture.area
        let registry = ComponentRegistry(workspace:service.host.directory)
        let gateway = OperationGateway(registry:registry)
        let installation = try await GoogleDriveContractTests.install(fixture,override:GoogleDriveWorkspaceTests.archive())
        try await store.update { state in
            state.components.areaMembers = [area.id:[installation.uuidString]]
        }
        let initial = await store.snapshot(), workspace = try #require(initial.workspaceID)
        if mode.hasPrefix("picker-") {
            // No connection exists yet. The browser can pick a shared ID using
            // either identity. Only the subsequent MCP search decides visibility.
            let common: [String:CJ] = ["workspaceID":.id(workspace),"revision":.int(initial.contextRevision ?? 0),
                "hostCapabilities":HostCapability.advertisement,"installation":.id(installation),"area":.id(area.id)]
            var pick = common
            pick["action"] = .string("googleDriveAgentPickerStart")
            pick["port"] = .int(50123)
            let challenge = try await gateway.manage(.object(pick),device:remote.id,service:service)
            let query = try #require(URLComponents(string:challenge.field("authorization"))?.queryItems)
            let state = try #require(query.first(where:{ $0.name == "state" })?.value)
            var finish = common
            finish["action"] = .string("googleDriveAgentPickerFinish")
            finish["flow"] = challenge["flow"]
            finish["response"] = .string("/oauth/googledriveagent-picker?state=" + state +
                "&code=one-file&picked_file_ids=drive-native&scope=https://www.googleapis.com/auth/drive.file")
            let submitted = try await gateway.manage(.object(finish),device:remote.id,service:service)
            #expect(submitted == .object(["submitted":.bool(true)]))
            #expect(await store.snapshot().components.connections.isEmpty && peer.calls == 0)
        }
        let start = try await gateway.manage(.object(["action":.string("oauthBegin"),
            "workspaceID":.id(workspace),"revision":.int(initial.contextRevision ?? 0),
            "hostCapabilities":HostCapability.advertisement,"installation":.id(installation),
            "entry":.string("googledriveagent"),"origin":.string(GoogleDriveAgentOAuth.origin),
            "declaration":.string("googledriveagent"),"name":.string("Hidden Drive alias"),"method":.string("oauth"),
            "drivePurpose":.string("googledriveagent"),"subject":.string("oauth"),"port":.int(50123),
            "scopes":.array(GoogleDriveAgentOAuth.scopes.map(CJ.string))]),
            device:owner.id,service:service)
        let items = try #require(URLComponents(string:start.field("authorization"))?.queryItems)
        let nonce = try #require(items.first(where: { $0.name == "state" })?.value)
        let callback = "/oauth/googledriveagent?state=" + nonce + "&iss=https%3A%2F%2Faccounts.google.com&code=synthetic"
        let linked = try await gateway.manage(.object(["action":.string("oauthPoll"),"response":.string(callback),
            "workspaceID":.id(workspace),"flow":try #require(start["flow"])]),device:owner.id,service:service)
        let id = try linked.identifier("connection")
        let model = ModelProfile(name:"Local",kind:.mock,endpoint:"",model:"context-fixture")
        let chat = Chat(title:"Synthetic",role:.area,areaID:area.id)
        let source = try await store.update { state in
            let binding: [String:CJ] = ["installation":.id(installation),"area":.id(area.id),"kind":.string("connector"),
                "entry":.string("googledriveagent"),"connection":.id(id),"manual":.bool(true),
                "operations":.array(["find","details","extract"].map(CJ.string))]
            for (field,value) in [("connection",CJ.null), ("eligible",.bool(true)),
                                  ("resources",.array([.string("foreign")])), ("operations",.array([.string("extract")]))] {
                var altered = binding
                altered[field] = value
                #expect(throws:(any Error).self) {
                    try state.saveBinding(.object(altered),registry:registry,device:owner.id)
                }
            }
            try state.saveBinding(.object(binding),registry:registry,device:owner.id)
            state.app.models = [model]
            state.app.chats = [chat]
            state.revise()
            return try #require(state.bindings?.last)
        }
        // An authorized Agent connection never supplies a Files location.
        let locations = try await service.fileLocation(.init(workspace:workspace,area:area.id),device:remote.id)
        #expect(locations.locations.isEmpty)
        let delivery = ComponentDelivery(testHostHandler:{ request in
            let state = await store.snapshot()
            let task = try #require(state.components.receipts[request.id]?["task"]?.uuid)
            let address = ServiceApprovals.Address(store,task:task,device:owner.id)
            let responder = Task {
                for _ in 0..<2000 {
                    try await Task.sleep(for:.milliseconds(10))
                    guard let prompt = await ServiceApprovals.shared.prompt(at:address) else { continue }
                    #expect(prompt.provider == "Google · Drive" && prompt.operationID == request.id)
                    #expect(prompt.message == "**Preview**\nOriginal")
                    #expect(await ServiceApprovals.shared.prompt(at:.init(store,task:task,device:UUID())) == nil)
                    if mode == "revoke" {
                        try await store.update { state in state.retireAccount(id); state.revise() }
                        return
                    }
                    let answer = ServiceApprovalAnswer(id:prompt.id,operationID:prompt.operationID,
                                                       choice:mode == "refuse" ? "DENY_ONCE" : "ALLOW_ONCE")
                    try await ServiceApprovals.shared.answer(answer,at:address)
                }
                Issue.record("Timed out waiting for confirmation")
            }
            defer { responder.cancel() }
            return try await ServiceHost.execute(request,transport:peer.transport)
        })
        var selected = TurnSelection(revision:await store.snapshot().contextRevision ?? 0)
        selected.lookup = true
        selected.approved = [source.id]
        selected.modelID = model.id
        let message = NewMessage(text:"Find agenda",modelID:model.id,approveCloud:false,
            cloudPreferenceRevision:nil,computerObservation:nil,attachments:nil,toolkitResourceID:nil,
            toolkitMailAccountID:nil,selection:selected)
        _ = try await service.message(in:chat.id,input:message,deviceID:remote.id)
        let task = try #require(try await store.claimQueuedReply()).run.id
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        func approve(_ name: String, _ args: CJ) async throws -> TurnSession {
            let pin = try #require(await latest().context.requests[task])
            let count = peer.calls
            await #expect(throws:ApprovalWait.self) {
                try await gateway.invokeAgent(store:store,request:pin,binding:source,operation:name,input:args,
                    host:service.host,delivery:delivery,requestKey:name)
            }
            let details = try await service.operationDetails(task,device:remote.id)
            let review = try #require(details.componentReview)
            #expect(peer.calls == count)
            let decision = OperationDecision(id:try review.identifier("operationID"),fingerprint:try review.field("digest"),
                                             sequence:try #require(details.sequence),approve:true)
            _ = try await service.decide(task,input:decision,device:remote.id)
            let claim = try #require(try await store.claimQueuedReply())
            let snapshot = await latest()
            let current = try #require(snapshot.context.requests[task])
            let context = try ChatContextPreparation.prepare(work:claim.run,model:model,snapshot:snapshot)
            var turn = try await TurnSession(current,latest:latest,work:claim.run,model:model,registry:registry,
                base:context,recovering:true,componentStore:store,componentHost:service.host,delivery:delivery)
            try await turn.continueActions(latest:latest)
            let checkpoint = try turn.evidence().checked(for:current)
            #expect(checkpoint.operations.allSatisfy { $0.target?.id != source.id })
            return turn
        }
        let search = CJ.object(["query":.string("Agenda")])
        if ["refuse","revoke"].contains(mode) {
            await #expect(throws:(any Error).self) { try await approve("find",search) }
            let state = await latest()
            if mode == "refuse" {
                let receipt = try #require(state.agentReceipts(task).first?.1)
                #expect(peer.calls == 2 && receipt["serviceApprovals"]?["declined"] == .int(1))
                #expect(receipt["serviceApprovers"]?.list == [.id(owner.id)])
                #expect(receipt["status"] == .string("failed"))
            } else { #expect(state.context.mail.isEmpty && peer.calls == 1) }
            #expect(await ServiceApprovals.shared.prompt(at:.init(store,task:task,device:remote.id)) == nil)
            return
        }
        _ = try await approve("find",search)
        let first = try #require(await latest().context.mail[task]?.evidence.values.first)
        if mode == "quota" {
            #expect(first == .object(["status":.string("rateLimited")]))
            #expect(peer.hits == ["server/discover","tools/list"])
            #expect(!FileManager.default.fileExists(atPath:peer.root.appending(path:"read").path))
            return
        }
        if mode == "rate" {
            #expect(first == .object(["status":.string("rateLimited")]))
            let quota = try #require(GoogleDriveAgentReview.installed?.quota)
            #expect(await quota.throttles == 1)
            return
        }
        if mode == "restricted" {
            #expect(first == .object(["status":.string("restricted")]))
            return
        }
        if mode == "picker-other" {
            #expect(first == .object(["status":.string("empty")]))
            #expect(peer.calls == 2 && !FileManager.default.fileExists(atPath:peer.root.appending(path:"read").path))
            return
        }
        let item = try #require(first["items"]?.list.first)
        #expect(item["id"] != .string("drive-native"))
        let target = try CJ.object(["id":#require(item["id"]), "version":#require(item["version"])])
        if mode == "details" {
            _ = try await approve("details",target)
            let after = await latest()
            #expect(after.context.mail[task]?.evidence.count == 2)
            #expect(peer.calls == 4 && !FileManager.default.fileExists(atPath:peer.root.appending(path:"read").path))
            return
        }
        if mode == "changed" {
            await #expect(throws:(any Error).self) { try await approve("extract",target) }
            let after = await latest()
            #expect(peer.calls == 8 && after.context.mail[task]?.evidence.count == 1)
            return
        }
        var turn = try await approve("extract",target)
        let text = try turn.plan(.reply,model:model).input.reviewableText()
        #expect(text.contains("Fixture excerpt"))
        for marker in ["Hidden Drive alias","drive-native","requestBinding","synthetic-mcp-access",
                       try item.field("id"), try item.field("version")] { #expect(!text.contains(marker)) }
        let final = await latest()
        #expect(peer.calls == 8)
        let receipt = try #require(final.agentReceipts(task).first { $0.1["serviceApprovals"]?["accepted"] == .int(3) }?.1)
        #expect(receipt["serviceApprovers"]?.list == [.id(owner.id)])
        for row in final.components.receipts.values {
            #expect(row["evidence"] == nil && row["resultDigest"] == nil)
        }
        for bytes in try [final.workspaceSnapshot()] + Array(final.workspaceRows().values) {
            let text = String(decoding:bytes,as:UTF8.self)
            for marker in ["Fixture excerpt","Preview**","ALLOW_ONCE","requestBinding","drive-native","synthetic-mcp-access"] {
                #expect(!text.contains(marker))
            }
        }
        if mode == "extract" {
            try await PrivateAgentRetention.verify(final,task:task,connection:id)
        }
        let result = try await gateway.manage(.object(["action":.string("disconnect"),"connection":.id(id),
            "revision":.int(final.contextRevision ?? 0)]),device:owner.id,service:service)
        #expect(result["provider"] == .string("accepted"))
        #expect(await latest().context.mail.isEmpty)
    }
}
#endif
