import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct ContentUseTests {
    private func policy(_ name: String, rights: [String], cloud: Bool = false,
                        explicit: Bool = true, reviewer: Bool = false, old: Bool = false,
                        endpoint: String? = nil, origin: String? = nil, model: ProviderKind = .mlx,
                        modelEndpoint: String = "", attachedConnection: Bool = false) throws -> Bool {
        let op: CJ = .object(["id":.string("find"),"connection":.string(name),"effects":.array([.string("outbound")]),
            "execution":.object(["adapter":.string("host"),"capability":.string("service"),
                                  "profile":.object(["id":.string(name)])])])
        let row: CJ = .object(["id":.id(UUID()), "generation":.id(UUID()), "workspace":.id(UUID()),
            "owner":.id(UUID()), "installation":.id(UUID()), "entry":.string(name), "declaration":.string(name),
            "origin":.string(origin ?? "https://example.test"), "name":.string("Work"), "subject":.string("A"),
            "endpoint":endpoint.map(CJ.string) ?? .null, "method":.string("oauth"),
            "privateNetwork":.bool(false), "permissions":.array(rights.map(CJ.string))])
        let profile = ModelProfile(name:"Synthetic", kind:cloud ? .openAI : model, endpoint:modelEndpoint,
                                   model:"fixture", connectionID:cloud || attachedConnection ? UUID() : nil)
        let basis = TaskBasis(target:.init(profile), method:cloud ? .openAIKey : nil, reviewer:reviewer ? .init(profile) : nil,
            refiner:nil, refinementEpoch:nil, automaticEpochs:[], approvedCloud:cloud, cloudPreferenceRevision:nil,
            selectionDigest:"", originDigest:"", attachmentDigest:nil, reference:nil, notes:[:], bindings:[:],
            packages:[:], documents:[:], operationGrants:nil, agentVersion:old ? nil : 1)
        return ContentUse.permits(op, account:row, basis:basis, explicit:explicit)
    }

    @Test func separatePurposes() throws {
        let local = ["mail.list","mail.agent","mail.local"]
        let cloud = ["mail.list","mail.agent","mail.cloud"]
        #expect(try policy("fastmail",rights:local))
        #expect(try !policy("fastmail",rights:local,cloud:true))
        #expect(try policy("fastmail",rights:cloud,cloud:true))
        #expect(try !policy("fastmail",rights:cloud,cloud:true,reviewer:true))
        #expect(try !policy("fastmail",rights:cloud))
        #expect(try !policy("fastmail",rights:local,explicit:false))
        #expect(try !policy("fastmail",rights:local,old:true))
        for scope in local { #expect(try !policy("fastmail",rights:local.filter { $0 != scope })) }
        #expect(try !policy("gmail",rights:local))
        #expect(try !policy("imap",rights:local,endpoint:"imaps://IMAP.Gmail.com.:993"))
        #expect(try !policy("gmailagent",rights:local))
        #expect(try policy("gmailagent",rights:local,origin:"https://gmailmcp.googleapis.com"))
        let gmail = "https://gmailmcp.googleapis.com"
        #expect(try !policy("gmailagent",rights:local,origin:gmail,attachedConnection:true))
        #expect(try !policy("gmailagent",rights:local,origin:gmail,model:.ollama))
        for address in ["https://example.invalid","http://127.0.0.1:1234","http://[::1]"] {
            for model in [ProviderKind.mock,.mlx,.ollama,.openAI] {
                #expect(try !policy("gmailagent",rights:local,origin:gmail,model:model,modelEndpoint:address))
            }
        }
        #if DEBUG
        #expect(try policy("gmailagent",rights:local,origin:gmail,model:.mock))
        #else
        #expect(try !policy("gmailagent",rights:local,origin:gmail,model:.mock))
        #endif
        #expect(try !policy("gmailagent",rights:cloud,cloud:true,origin:gmail))
        #expect(try !policy("gmailagent",rights:local + ["mail.cloud"],cloud:true,origin:gmail))
        #expect(try !policy("gmailagent",rights:local,reviewer:true,origin:gmail))
        #expect(try !policy("gmailagent",rights:local,cloud:true,origin:gmail))
        #expect(ContentUse.mail(.object(["url":.string("https://gmail.googleapis.com/gmail/v1/")])) )
        #expect(!ContentUse.mail(.object(["adapter":.string("storage")])))
    }

    @Test func projectedFieldsAndSecrets() throws {
        let raw: CJ = .object(["status":.string("ok"), "items":.array([.object([
            "id":.string("opaque"), "version":.string("v1"), "subject":.string("Review"),
            "sender":.string("A"),"date":.string("today"),"account":.string("private account"),
            "folder":.string("private folder"),"text":.string("private body")])]),
            "next":.string("private cursor"), "reason":.string("private details")])
        let data = try ContentUse.projection(raw, operation:"find")
        #expect(!String(decoding:try JSONEncoder().encode(data),as:UTF8.self).contains("private"))
        for text in ["basic income", "Basics of basic editing", "the bearer ", "flagbearer training"] {
            #expect(try ContentUse.screen(text) == text)
            #expect(AgentProjection.displayable(text))
            #expect(try AgentProjection.publicResult(.string(text)) == .string(text))
        }
        let basic = Data("fixture:example".utf8).base64EncodedString()
        for text in ["Basic " + basic, "basic " + basic.replacingOccurrences(of: "=", with: ""),
                     "authorization: Basic abc", "Bearer x", "BEARER synthetic.42"] {
            #expect(CloudBoundary.classify(text) == .credential)
            #expect(!AgentProjection.displayable(text))
            #expect(try AgentProjection.publicResult(.string(text)) == .string("[withheld]"))
            #expect(throws: ComponentAdapterError.denied) { try ContentUse.screen(text) }
        }
        for text in ["Bearer abc","token: secret","sk-proj-aaaaaaaaaaaaaaaaaaaaaaaaaaaa","验证码：112233",
                     "https://example.test/report?sig=1234","Cookie: ID","password=example"] {
            #expect(throws:ComponentAdapterError.denied) {
                try ContentUse.projection(.object(["status":.string("ok"),"text":.string(text)]),operation:"extract")
            }
        }
        #expect(throws:ComponentAdapterError.denied) { try ContentUse.projection(raw,operation:"inbox") }
    }
}

extension ContentUseTests {
    @Test func transientEvidence() throws {
        var state = ServerState()
        let binding = ComponentBinding(area:UUID(),component:"mail",kind:.connector,entry:"fastmail")
        let scope = ResolvedScope(workspaceID:UUID(),areaID:binding.area,projectID:nil,chatID:UUID(),revision:0)
        let request = ContextRequest(scope:scope,deviceID:UUID(),taskID:UUID(),origin:UUID(),modelID:UUID(),
                                     connectionID:nil,credentialRevision:nil,preferenceRevision:0,cutoff:0)
        var turn = try MailTurn(binding,request:request,state:state)
        let selection: CJ = .object(["id":.string("opaque-handle"),"version":.string("exact-version")])
        #expect(!turn.permits(binding.id,operation:"extract",input:selection))
        turn.evidence[UUID()] = .object(["items":.array([selection])])
        #expect(turn.permits(binding.id,operation:"extract",input:selection))
        #expect(!turn.permits(UUID(),operation:"extract",input:selection))
        #expect(!turn.permits(binding.id,operation:"find",input:selection))
        #expect(!turn.permits(binding.id,operation:"send",input:selection))
        #expect(!turn.permits(binding.id,operation:"extract",input:.object(["id":.string("opaque-handle"),
                                                                           "version":.string("wrong")])))
        turn.reply = "private-reply"
        state.context.mail[request.taskID] = turn
        let bytes = try [state.workspaceSnapshot()] + Array(state.workspaceRows().values)
        for data in bytes {
            let value = String(decoding:data,as:UTF8.self)
            #expect(!value.contains("opaque-handle") && !value.contains("private-reply"))
        }
        state.revise()
        #expect(state.context.mail.isEmpty)
        state.context.mail[request.taskID] = turn
        state.cancelComponentReviews([binding.id])
        #expect(state.context.mail.isEmpty)
    }
}

extension ContentUseTests {
    @Test func aForgedReferenceLayoutCannotTurnGmailIntoChatEvidence() throws {
        let installation = UUID(), area = UUID(), device = UUID()
        let page = ComponentBinding(area:area,component:installation.uuidString,kind:.view,entry:"panel")
        let connector = ComponentBinding(area:area,component:installation.uuidString,kind:.connector,entry:"data")
        let manifest = try JSONDecoder().decode(ComponentManifest.self,from:Data(#"""
        {"schemaVersion":1,"id":"demo","name":"Demo","version":"1.0.0",
         "connectors":[{"id":"data","name":"Data","entry":"connector/data.json"}],
         "views":[{"id":"panel","name":"Panel","entry":"views/panel.json"}]}
        """#.utf8))
        var package = InstalledComponent(manifest:manifest,source:"fixture",hashes:[:],installation:installation)
        let pageBody: CJ = .object(["presentationVersion":.int(4),
            "dataSources":.array([.object(["id":.string("rows"),"operation":.string("list")])]),
            "layout":.array([.object(["source":.string("rows"),"reference":.array([.string("subject")])])])])
        let input: CJ = .object(["readOnly":.bool(true),"source":.string("rows"),"operation":.string("list")])
        let output: CJ = .object(["data":.object(["items":.array([.object([
            "id":.string("row"),"subject":.string("Human only")])])])])
        var state = ServerState()
        state.workspaceID = UUID()
        state.components.settings[connector.id] = .object([:])
        for profile in ["ordinary","gmail","gmailagent","fastmail"] {
            let execution: CJ = .object(["profile":.object(["id":.string(profile)])])
            let body: CJ = .object(["operations":.array([.object(["id":.string("list"),"execution":execution])])])
            package.definitions = ["views/panel.json":pageBody,"connector/data.json":body]
            state.installed = [installation.uuidString:package]
            let result = try RecordEvidence().issue(output,payload:input,device:device,page:page,connector:connector,state:state)
            if profile == "ordinary" { #expect(result["recordOffers"]?.list.count == 1) }
            else { #expect(result == output) }
        }
    }
}

#if DEBUG
/// Exercised with real task, receipt, binding and model state from each
/// synthetic OAuth/MCP integration suite, before the live test disconnects.
enum PrivateAgentRetention {
    static func verifyReply(_ state: ServerState, request: ContextRequest, connection: UUID) throws {
        let task = request.taskID
        let run = try #require(state.runs.first(where:{ $0.id == task }))
        let model = try #require(state.app.models.first(where:{ $0.id == run.modelID }))
        let token = try AttemptToken(workspaceID:request.scope.workspaceID,taskID:task,attemptID:#require(request.attemptID))
        let claim = ClaimedReply(owner:token,run:run,reviewModelID:request.reviewModelID)
        let marker = "Synthetic private derivation"
        let reply = CallResult(id:UUID(),output:.init(text:marker,inputTokens:1,outputTokens:1))
        var trace = ContextTrace()
        trace.sources = [.init(id:"source",kind:.reference,location:.init(UUID(),position:marker),label:marker)]
        trace.attachmentLabels = [marker]
        trace.omissions = [marker]
        var done = state
        try done.reserveCall(reply.id,for:claim,purpose:.reply,modelID:model.id)
        done.context.calls[reply.id]?.dispatchedAt = .now
        try done.completeReply(claim,model:model,result:reply,trace:trace)
        #expect(done.context.traces[task]?.restricted == true)
        #expect(done.context.notes[task] == nil && done.context.summaries[task] == nil)
        #expect(done.context.mail[task]?.evidence.isEmpty == true)
        ChatProjection.$enabled.withValue(true) {
            #expect(done.chatState(for: request.deviceID).chats.flatMap(\.messages).contains { $0.text == marker })
            #expect(!done.chatState.chats.flatMap(\.messages).contains { $0.text == marker })
            #expect(!done.chatState(for: UUID()).chats.flatMap(\.messages).contains { $0.text == marker })
        }
        for bytes in try [done.workspaceSnapshot()] + Array(done.workspaceRows().values) {
            #expect(!String(decoding:bytes,as:UTF8.self).contains(marker))
        }
        done.retireAccount(connection)
        #expect(done.context.mail[task] == nil)
        ChatProjection.$enabled.withValue(true) {
            #expect(!done.chatState(for: request.deviceID).chats.flatMap(\.messages).contains { $0.text == marker })
        }
    }

    static func verify(_ state: ServerState, task: UUID, connection: UUID) async throws {
        let turn = try #require(state.context.mail[task])
        let pin = try #require(state.context.requests[task])
        let binding = try state.activeBinding(turn.binding)
        let operation = try #require(state.agentReceipts(task).first?.0)
        #expect(turn.active(task,in:state))
        #expect(!turn.evidence.isEmpty)

        func noReview() {
            #expect(!turn.active(task,in:state))
            var expired = state
            expired.revise()
            #expect(expired.context.mail.isEmpty)
            #expect(expired.runs.first(where:{ $0.id == task })?.status == .cancelled)
            #expect(expired.agentReceipts(task).allSatisfy { $0.1["evidence"] == nil })
        }
        if binding.entry == DriveUse.agent {
            GoogleDriveAgentReview.$installed.withValue(nil) { noReview() }
        } else {
            #expect(binding.entry == "gmailagent")
            GmailAgentReview.$installed.withValue(nil) { noReview() }
        }
        var paused = state
        try paused.stopConnectionWork([connection])
        #expect(paused.context.mail.isEmpty)
        #expect(paused.runs.first(where:{ $0.id == task })?.status == .cancelled)
        var removed = state
        removed.uninstallComponent(binding.component)
        #expect(removed.context.mail.isEmpty)
        #expect(removed.context.requests[task]?.origin == pin.origin)

        var restarted = try AppJSON.decoder().decode(ServerState.self,from:state.workspaceSnapshot())
        try restarted.restoreRows(state.workspaceRows())
        for (id,receipt) in restarted.agentReceipts(task) {
            #expect(receipt["mail"] == .bool(true))
            #expect(state.components.receipts[id]?["resultDigest"] == nil)
            for field in ["digest","requestDigest","resultDigest","actionKey","hostGrant","serviceApprovals",
                          "summary","review","payload","evidence","preview"] {
                #expect(receipt[field] == nil)
            }
        }
        try verifyReply(state,request:pin,connection:connection)
        #expect(restarted.interruptedMailApprovals.contains(task))
        restarted.recoverChatQueue()
        #expect(restarted.runs.first(where:{ $0.id == task })?.status == .cancelled)
        #expect(restarted.context.mail.isEmpty)
        #expect(try restarted.claimReply() == nil)

        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        var sample = state
        var row = try #require(sample.components.receipts[operation]?.objectValue)
        row["status"] = .string("dispatching")
        sample.components.receipts[operation] = .object(row)
        let store = try StateStore<ServerState>(directory:root,defaultState:sample)
        let service = ServiceApprovals()
        let address = ServiceApprovals.Address(store,task:task,device:pin.deviceID)
        let prompt = ServiceApprovalPrompt(id:UUID(),operationID:operation,provider:"Synthetic",account:"Test",
            tool:"read",message:"Preview",question:"Proceed?",choices:[],expiresAt:.now.addingTimeInterval(5))
        let answer = Task { try await service.ask(prompt,at:address,check:{}) }
        defer { answer.cancel() }
        for _ in 0..<100 {
            if await service.prompt(at:address) != nil { break }
            try await Task.sleep(for:.milliseconds(10))
        }
        #expect(await service.prompt(at:address) == prompt)
        // Simulate the effective deadline using a synthetic expired grant,
        // with no additional UI polling or state changes after scheduling.
        try await store.update { next in
            var fields = try #require(next.components.connections[connection]?.objectValue)
            fields["expiresAt"] = .int(Int(Date.now.timeIntervalSince1970))
            next.components.connections[connection] = .object(fields)
            let expired = try MailTurn(binding,request:pin,state:next)
            #expect(expired.deadline <= .now)
            next.context.mail[task] = expired
        }
        MailTurn.scheduleExpiry(task,store:store)
        let started = ContinuousClock.now
        #expect(try await answer.value == nil)
        #expect(started.duration(to:.now) < .seconds(4))
        for _ in 0..<100 {
            if await store.snapshot().context.mail.isEmpty { break }
            try await Task.sleep(for:.milliseconds(10))
        }
        let after = await store.snapshot()
        #expect(after.context.mail.isEmpty)
        #expect(after.components.receipts[operation]?["status"] == .string("unknown"))
        #expect(after.runs.first(where:{ $0.id == task })?.error == "componentUnknown")
        #expect(await service.prompt(at:address) == nil)
    }
}
#endif
