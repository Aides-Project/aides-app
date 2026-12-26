#if DEBUG
import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

extension GmailMCPTests {
    @Test func reviewedReadOnlyGrantAndRetirement() async throws {
        try await loopback { peer in
            try peer.scenario("readonly")
            let fixture = try GmailAgentOAuthTests.review()
            let scope = "https://www.googleapis.com/auth/gmail.messages.readonly"
            let record = TrustedOAuth.Registration(review:.init(environment:.testing,service:.gmailagent,
                reference:"gmailagent.testing.1",checks:[.publicClient,.identity,.refresh,.revocation,.distribution,
                    .loopbackPKCE,.standardTier,.verifiedDeletion,.regionalAccess,.adminAccess,.agentClient,.mcpAPI,.limitedUse],
                scopes:["openid",scope]),clientID:fixture.clientID,
                agent:.init(firstObtained:fixture.firstObtained,pins:fixture.pins,dailyLimit:100,
                            standardTier:true,verifiedDeletion:true))
            let catalog = TrustedOAuth.Catalog(testing:[.init(service:.gmailagent,registration:record)],production:[])
            let approved = try #require(catalog.registration(.gmailagent,in:.testing))
            let review = try #require(GmailAgentReview.review(approved))
            let provider = try GmailAgentOAuth.profile(review)
            let callback = try await OAuthCallback(provider:provider,expiry:.now + .seconds(30))
            defer { callback.close() }
            let fields: [String:CJ] = ["id":.id(UUID()),"generation":.id(UUID()),
                "workspace":.id(UUID()),"owner":.id(UUID()),"installation":.id(UUID()),
                "entry":.string("gmailagent"),"declaration":.string("gmailagent"),"origin":.string(GmailAgentOAuth.origin),
                "name":.string("Test"),"subject":.string("synthetic-user"),"method":.string("oauth"),
                "privateNetwork":.bool(false),"permissions":.array(["mail.agent","mail.list","mail.local"].map(CJ.string))]
            let account = try HostAccount.decode(.object(fields))
            var expanded = fields
            expanded["permissions"] = .array(account.scopes.union(["mail.trash"]).map(CJ.string))
            let write = try HostAccount.decode(.object(expanded))
            await #expect(throws:ComponentAdapterError.denied) {
                try await provider.begin(write,callback:callback,transport:peer.transport)
            }
            let (url, registration) = try await provider.begin(account,callback:callback,transport:peer.transport)
            let items = try #require(URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems)
            let granted = try #require(items.first(where:{ $0.name == "scope" })?.value)
            #expect(Set(granted.components(separatedBy:" ")) == [scope,"openid"])
            let secret = try await provider.exchange(.code("synthetic",callback),account:account,
                                                      registration:registration,transport:peer.transport)
            let refresh = try #require(secret.refresh)
            let renewed = try await provider.exchange(.refresh(refresh),account:account,registration:registration,
                                                       transport:peer.transport)
            #expect(renewed.refresh == refresh && provider.accepts(renewed,for:account))
            #expect(!provider.accepts(renewed,for:write))
            try peer.scenario("shrunk")
            await #expect(throws:ComponentAdapterError.denied) {
                try await provider.exchange(.refresh(refresh),account:account,registration:registration,
                                            transport:peer.transport)
            }
            #expect(await GmailAgentOAuth.withdrawRetired(renewed,for:account,transport:peer.transport) == "accepted")
            #expect(await GmailOAuth.withdrawRetired(renewed,for:account,transport:peer.transport) == "unconfirmed")
            #expect(peer.hits.isEmpty)
        }
    }

    @Test(arguments:["foreign","overgrant"])
    func gmailAgentRejectsCredential(_ scenario: String) async throws {
        try await loopback { peer in
            let provider = try GmailAgentOAuth.profile(GmailAgentOAuthTests.review())
            let callback = try await OAuthCallback(provider:provider,expiry:.now + .seconds(30))
            defer { callback.close() }
            let account = try HostAccount.decode(.object(["id":.id(UUID()),"generation":.id(UUID()),
                "workspace":.id(UUID()),"owner":.id(UUID()),"installation":.id(UUID()),
                "entry":.string("gmailagent"),"declaration":.string("gmailagent"),"origin":.string(GmailAgentOAuth.origin),
                "name":.string("Test"),"subject":.string("synthetic-user"),"method":.string("oauth"),
                "privateNetwork":.bool(false),"permissions":.array(GmailAgentOAuth.scopes.map(CJ.string))]))
            try peer.scenario(scenario)
            let (_, registration) = try await provider.begin(account,callback:callback,transport:peer.transport)
            await #expect(throws:ComponentAdapterError.denied) {
                try await provider.exchange(.code("synthetic",callback),account:account,registration:registration,
                                            transport:peer.transport)
            }
            #expect(peer.hits.isEmpty)
        }
    }

    private static let writeTrials = ["send","reply","forward","denyDraft","denySend","denyGoogle","edited","hidden",
                                      "stale","lost","lostConfirmation","injected","sourceEdited","badReplyTo","misdirected","remembered"]
    @Test(arguments:writeTrials)
    func gmailAgentWriting(_ trial: String) async throws {
        try await gmailAgentWorkspace(trial)
    }

    @Test(arguments:["extract","archive","paired","trash","decline","revoke","changed","changedAtPrompt","unconfirmed","rejectWrite"])
    func gmailAgentWorkspace(_ trial: String) async throws {
        try await loopback { peer in
            let review = try GmailAgentOAuthTests.review()
            let provider = try GmailAgentOAuth.profile(review)
            try peer.scenario(Self.writeTrials.contains(trial) ? "compose" : "workspace")
            try await OAuthCoordinator.$current.withValue(OAuthCoordinator(providers:[provider],transport:peer.transport)) {
                try await GmailAgentReview.$installed.withValue(review) {
                    try await exerciseAgent(peer,trial:trial)
                }
            }
        }
    }

    private func fixture() throws -> LocalImport {
        if let archive = ProcessInfo.processInfo.environment["AIDES_TEST_GMAIL_AGENT_ARCHIVE"] {
            return try ComponentArchive.unpack(Data(contentsOf:URL(filePath:archive)))
        }
        let manifest = #"""
        {"id":"email","name":"Demo","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
        "connectors":[{"id":"gmailagent","name":"Agent","entry":"connector/source.json"}]}
        """#
        let operations = GmailAgentService.routes.map { route in
            #"""
            {"id":"\#(route.operation)","name":"Test","effects":["\#(route.action == "send" ? "create" : route.action)","outbound"],"availability":["agent"],
            "connection":"gmailagent","input":{"type":"object","additionalProperties":true},
            "output":{"type":"object","additionalProperties":true},
            "execution":{"adapter":"host","capability":"service","action":"\#(route.action)","version":1,"profile":{"id":"gmailagent"}}}
            """#
        }
        let body = #"""
        {"connections":[{"id":"gmailagent","origin":"https://gmailmcp.googleapis.com"}],"operations":[\#(operations.joined(separator:","))]}
        """#
        let files = ["component.json":Data(manifest.utf8),"connector/source.json":Data(body.utf8)]
        return LocalImport(source:try TaskBasis.fingerprint(files),files:files)
    }

    private func exerciseAgent(_ peer: Peer, trial: String) async throws {
        let service = try await AidesService(host:peer.host)
        let store = service.store
        let owner = PairedDevice(name:"Host"), remote = PairedDevice(name:"Remote")
        let area = Area(name:"Mail",icon:.book,sortOrder:0)
        let registry = ComponentRegistry(workspace:peer.host.directory)
        let gateway = OperationGateway(registry:registry)
        let archive = try fixture()
        let installation = try await store.update { state in
            state.app.devices += [owner,remote]
            var profile = DeviceProfile(owner.id,alias:"Host",enabled:false)
            profile.verifiedHost = true
            state.devices = DeviceBoard()
            state.devices?.host = owner.id
            state.devices?.profiles = [profile]
            state.app.areas.append(area)
            try registry.install(archive,state:&state)
            var installed = try #require(state.installed?.values.first)
            GmailInstallation.markFixtureTrusted(&installed)
            state.installed?[installed.storageKey] = installed
            let id = try #require(installed.installation)
            state.components.areaMembers = [area.id:[id.uuidString]]
            return id
        }
        let initial = await store.snapshot(), workspace = try #require(initial.workspaceID)
        let writing = Self.writeTrials.contains(trial)
        let routes = GmailAgentService.routes.filter { writing || !$0.scopes.contains("mail.draft") }
        let permissions = Set(routes.flatMap(\.scopes)).union(["mail.local"])
        let paired = trial == "paired"
        let initiator = paired ? remote.id : owner.id
        let discovery = try await gateway.manage(.object(["action":.string("oauthProfiles"),
            "workspaceID":.id(workspace),"installation":.id(installation),"entry":.string("gmailagent")]),
            device:initiator,service:service)
        #expect(discovery["availability"] == .string("available"))
        #expect(discovery["profiles"]?.list.contains { $0["id"] == .string("gmail") } == false)
        var fields: [String:CJ] = ["action":.string("oauthBegin"),
            "workspaceID":.id(workspace),"revision":.int(initial.contextRevision ?? 0),
            "hostCapabilities":HostCapability.advertisement,"installation":.id(installation),
            "entry":.string("gmailagent"),"origin":.string(GmailAgentOAuth.origin),"declaration":.string("gmailagent"),
            "name":.string("Hidden mailbox alias"),"method":.string("oauth"),
            "subject":.string(paired ? "oauth" : "synthetic-user"),"scopes":.array(permissions.map(CJ.string))]
        if paired { fields["port"] = .int(50139) }
        let start = try await gateway.manage(.object(fields),device:initiator,service:service)
        let items = try #require(URLComponents(string:start.field("authorization"))?.queryItems)
        let redirect = try #require(items.first(where: { $0.name == "redirect_uri" })?.value)
        let nonce = try #require(items.first(where: { $0.name == "state" })?.value)
        let query = "?code=synthetic&state=" + nonce + "&iss=https%3A%2F%2Faccounts.google.com"
        let poll: CJ
        if paired {
            #expect(redirect == "http://127.0.0.1:50139/oauth/gmailagent")
            poll = .object(["action":.string("oauthPoll"),"workspaceID":.id(workspace),
                            "flow":try #require(start["flow"]),"response":.string("/oauth/gmailagent" + query)])
            await #expect(throws:ComponentAdapterError.denied) {
                try await gateway.manage(poll,device:owner.id,service:service)
            }
        } else {
            let callback = try #require(URL(string: redirect + query))
            let (_, response) = try await URLSession(configuration:.ephemeral).data(from:callback)
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
            poll = .object(["action":.string("oauthPoll"),"workspaceID":.id(workspace),"flow":try #require(start["flow"])])
        }
        let linked = try await gateway.manage(poll,device:initiator,service:service)
        if paired {
            await #expect(throws:ComponentAdapterError.denied) {
                try await gateway.manage(poll,device:initiator,service:service)
            }
        }
        let id = try linked.identifier("connection")
        let source = try await store.update { state in
            try state.saveBinding(.object(["installation":.id(installation),"area":.id(area.id),"kind":.string("connector"),
                "entry":.string("gmailagent"),"connection":.id(id),"eligible":.bool(true),
                "operations":.array(routes.map { .string($0.operation) })]),registry:registry)
            return try #require(state.bindings?.last)
        }
        let account = try HostAccount.decode(#require(await store.snapshot().components.connections[id]))
        if paired {
            #expect(account.owner == owner.id && account.authorizedBy == remote.id && account.subject == "synthetic-user")
        }
        let delivery = ComponentDelivery(testHostHandler:{ request in
            let state = await store.snapshot()
            let task = try #require(state.components.receipts[request.id]?["task"]?.uuid)
            let address = ServiceApprovals.Address(store,task:task,device:remote.id)
            let responder = Task {
                for _ in 0..<9000 {
                    try await Task.sleep(for:.milliseconds(10))
                    guard let prompt = await ServiceApprovals.shared.prompt(at:address) else { continue }
                    #expect(prompt.account == account.name && prompt.operationID == request.id)
                    if writing {
                        try await Self.answerWriting(prompt,trial:trial,peer:peer,address:address)
                        continue
                    }
                    #expect(prompt.message == "**Preview**\nOriginal")
                    let hostAddress = ServiceApprovals.Address(store,task:task,device:owner.id)
                    #expect(await ServiceApprovals.shared.prompt(at:hostAddress) == prompt)
                    #expect(await ServiceApprovals.shared.prompt(at:.init(store,task:task,device:UUID())) == nil)
                    #expect(prompt.choices.count == (prompt.tool == "trash_message" ? 2 : 3))
                    #expect(prompt.choices.last?.persistent == (prompt.tool != "trash_message"))
                    if trial == "revoke" {
                        try await store.update { state in state.retireAccount(id); state.revise() }
                        return
                    }
                    if trial == "changedAtPrompt", prompt.tool == "update_message_labels" {
                        try Data().write(to:peer.root.appending(path:"changed"))
                    }
                    let deny = trial == "decline" || (trial == "rejectWrite" && prompt.tool == "update_message_labels")
                    let answer = ServiceApprovalAnswer(id:prompt.id,operationID:prompt.operationID,
                                                       choice:deny ? "DENY_ONCE" : "ALLOW_ONCE")
                    let grants = await store.snapshot().components.receipts[request.id]?["serviceApprovals"]?["accepted"]?.intValue ?? 0
                    try await ServiceApprovals.shared.answer(answer,at:grants == 1 ? address : hostAddress)
                }
                Issue.record("Unexpected wait for service approval")
            }
            defer { responder.cancel() }
            return try await ServiceHost.execute(request,transport:peer.transport)
        })
        let model = ModelProfile(name:"Local",kind:.mock,endpoint:"",model:"context-fixture")
        let chat = Chat(title:"Synthetic",role:.area,areaID:source.area)
        try await store.update { state in
            state.app.models = [model]
            state.app.chats = [chat]
            state.contextRevision = state.contextRevision ?? 0
            state.revise()
        }
        let state = await store.snapshot()
        var selected = TurnSelection(revision:state.contextRevision ?? 0)
        selected.lookup = true
        selected.approved = [source.id]
        selected.modelID = model.id
        let message = NewMessage(text:writing ? "Please check Gmail and send the reviewed email?" : "Find agenda",modelID:model.id,approveCloud:false,
            cloudPreferenceRevision:nil,computerObservation:nil,attachments:nil,toolkitResourceID:nil,
            toolkitMailAccountID:nil,selection:selected)
        _ = try await service.message(in:chat.id,input:message,deviceID:remote.id)
        let task = try #require(try await store.claimQueuedReply()).run.id
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        func approve(_ name: String, _ args: CJ) async throws {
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
            if ["extract","change","trash"].contains(name) {
                // The planner stops after private contents or a mutation. A
                // direct gateway call must not start a new approval either.
                let item = try #require(snapshot.context.mail[task]?.evidence.values
                    .compactMap { $0["items"]?.list.first }.first)
                let next: CJ = .object(["id":try #require(item["id"]),"version":try #require(item["version"])])
                let before = peer.calls
                await #expect(throws:ComponentAdapterError.denied) {
                    try await gateway.invokeAgent(store:store,request:current,binding:source,
                        operation:name == "trash" ? "extract" : "trash",input:next,
                        host:service.host,delivery:delivery,requestKey:"after-terminal")
                }
                #expect(peer.calls == before)
                #expect(await latest().agentReceipts(task).count == 2)
            }
            if name == "extract" {
                let plan = try turn.plan(.reply,model:model)
                let body = try plan.input.reviewableText()
                #expect(body.contains("Safe message"))
                for marker in ["Agenda m0","Hidden mailbox alias","Preview**","synthetic-mcp-access"] {
                    #expect(!body.contains(marker))
                }
                let policy = DispatchPolicy(claim:claim,model:model,plan:plan,registry:registry)
                let client = ModelClient(exchange:{ _ in
                    Issue.record("Private model input must not reach HTTP")
                    throw ModelExecutionError.unavailable
                }, exchangeLines:{ _,_ in
                    Issue.record("Private model input must not reach streaming HTTP")
                    throw ModelExecutionError.unavailable
                })
                let models = ModelGateway(host:service.host,store:store,chatGPT:service.chatGPT,
                                          localModels:service.localModels,client:client)
                // Withdraw the review after building a real request, then
                // narrow the account in a copy of the same workspace. Neither
                // case may reach a model or retain an active evidence lease.
                let active = await latest()
                let calls = active.context.calls.count
                await GmailAgentReview.$installed.withValue(nil) {
                    await #expect(throws:ApprovalExpired.self) { try await models.invoke(policy) }
                    #expect(await latest().context.calls.count == calls)
                }
                var narrowed = active
                var accountFields = try #require(narrowed.components.connections[id]?.objectValue)
                accountFields["permissions"] = .array(account.scopes.subtracting(["mail.body"]).map(CJ.string))
                narrowed.components.connections[id] = .object(accountFields)
                #expect(throws:ApprovalExpired.self) { try policy.validate(narrowed) }
                narrowed.revise()
                #expect(narrowed.context.mail[task] == nil)
                let result = try await models.invoke(policy)
                #expect(result.output.text.contains("Safe message"))
                try await store.update { next in
                    try next.completeReply(claim,model:model,result:result,trace:plan.trace)
                }
                let done = await latest()
                #expect(done.context.traces[task]?.restricted == true)
                #expect(done.context.traces[task]?.sources.isEmpty == true)
                ChatProjection.$enabled.withValue(true) {
                    #expect(done.chatState(for: remote.id).chats.first?.messages.last?.text == result.output.text)
                    #expect(done.chatState(for: owner.id).chats.first?.messages.last?.privateReplyExpiry == nil)
                }
                #expect(done.context.notes[task] == nil && done.context.summaries[task] == nil)
                let disk = try #require(try StateStore<ServerState>.readExisting(directory:service.host.directory))
                for data in try [disk.workspaceSnapshot()] + Array(disk.workspaceRows().values) {
                    #expect(!String(decoding:data,as:UTF8.self).contains("Safe message"))
                }
                try await store.update { next in next.retireAccount(id); next.revise() }
                let revoked = await latest()
                ChatProjection.$enabled.withValue(true) {
                    #expect(revoked.chatState(for: remote.id).chats.first?.messages.last?.text != result.output.text)
                }
            }
            if name == "draft" {
                let plan = try #require(try turn.planningItems().first?.text)
                #expect(plan.contains("Gmail draft only.") && !plan.contains("Synthetic body"))
            }
        }
        let search = CJ.object(["keyword":.string("Agenda")])
        if writing {
            try await Self.verifyWriting(trial,task:task,peer:peer,latest:latest,approve:approve) { name, args in
                let pin = try #require(await latest().context.requests[task])
                _ = try await gateway.invokeAgent(store:store,request:pin,binding:source,operation:name,input:args,
                    host:service.host,delivery:delivery,requestKey:name)
            }
            return
        }
        if ["decline","revoke"].contains(trial) {
            await #expect(throws:(any Error).self) { try await approve("find",search) }
            #expect(peer.calls == (trial == "decline" ? 2 : 1))
            let state = await latest()
            if trial == "decline" {
                #expect(state.agentReceipts(task).first?.1["serviceApprovals"]?["declined"] == .int(1))
                #expect(state.agentReceipts(task).first?.1["serviceApprovers"]?.list == [.id(owner.id)])
            } else { #expect(state.context.mail.isEmpty) }
            #expect(await ServiceApprovals.shared.prompt(at:.init(store,task:task,device:remote.id)) == nil)
            return
        }
        try await approve("find",search)
        let item = try #require(await latest().context.mail[task]?.evidence.values.first?["items"]?.list.first)
        var target: [String:CJ] = ["id":try #require(item["id"]),"version":try #require(item["version"])]
        if trial == "extract" {
            let pin = try #require(await latest().context.requests[task])
            await #expect(throws:ComponentAdapterError.denied) {
                try await gateway.invokeAgent(store:store,request:pin,binding:source,operation:"extract",
                    input:.object(["id":.string("forged"),"version":.string("1")]),host:service.host,delivery:delivery,
                    requestKey:"forged")
            }
            try await approve("extract",.object(target))
            #expect(peer.calls == 6)
            return
        }
        if trial != "trash" { target["change"] = .string("archive") }
        if ["changed","changedAtPrompt","unconfirmed","rejectWrite"].contains(trial) {
            try Data().write(to:peer.root.appending(path:trial))
            let arguments = CJ.object(target)
            await #expect(throws:(any Error).self) { try await approve("change",arguments) }
            let output = await latest()
            let row = try #require(output.agentReceipts(task).first { $0.1["operation"] == .string("change") }?.1)
            #expect(row["status"] == .string(trial == "unconfirmed" ? "unknown" : "failed"))
            #expect(peer.calls == (trial == "changed" ? 4 : trial == "rejectWrite" ? 8 : trial == "changedAtPrompt" ? 9 : 12))
            #expect(FileManager.default.fileExists(atPath:peer.root.appending(path:"archived").path) == (trial == "unconfirmed"))
            return
        }
        try await approve(trial == "trash" ? "trash" : "change",.object(target))
        let final = await latest()
        #expect(peer.calls == 12)
        #expect(final.context.mail[task]?.evidence.values.contains(.object(["status":.string("verified")])) == true)
        let receipt = try #require(final.agentReceipts(task).first { $0.1["serviceApprovals"]?["accepted"] == .int(5) }?.1)
        #expect(receipt["serviceApprovers"]?.list == [.id(remote.id),.id(owner.id)])
        let summary = try await service.operationDetails(task,device:owner.id,summaryOnly:true)
        #expect(summary.originDevice == remote.id && summary.approver == remote.id)
        #expect(summary.serviceApprover == owner.id && summary.executionDevice == owner.id)
        for bytes in try [final.workspaceSnapshot()] + Array(final.workspaceRows().values) {
            let text = String(decoding:bytes,as:UTF8.self)
            for marker in ["Agenda m0","Safe message","Preview**","ALLOW_ONCE","requestBinding","synthetic-mcp-access"] {
                #expect(!text.contains(marker))
            }
        }
        if trial == "archive" {
            try await PrivateAgentRetention.verify(final,task:task,connection:id)
        }
        let result = try await gateway.manage(.object(["action":.string("disconnect"),"connection":.id(id),
            "revision":.int(final.contextRevision ?? 0)]),device:owner.id,service:service)
        #expect(result["provider"] == .string("accepted"))
        #expect(await latest().context.mail.isEmpty)
        #expect(throws:ComponentAdapterError.unavailable) { try HostAccountVault(host:peer.host).read(account) }
    }
}
#endif
