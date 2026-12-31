#if DEBUG
import Foundation
import Synchronization
import Testing
import Vapor
import AidesCore
@testable import AidesExecution
@testable import AidesServer

/// A real AgentRuntime turn. Script only generation, using exclusively the
/// blocks provided to the model (never the vault, TurnSession or receipts).
struct FileAgentTests {
    private func archive() throws -> LocalImport {
        if let file = ProcessInfo.processInfo.environment["AIDES_FILES_ZIP"] {
            return try ComponentArchive.unpack(Data(contentsOf:URL(fileURLWithPath:file)))
        }
        let manifest = #"""
        {"id":"files","name":"Files","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
         "connectors":[{"id":"files","name":"Files","entry":"connector/files.json"}],
         "skills":[{"id":"organize","name":"Organize","entry":"skills/organize/SKILL.md","requires":["connector:files"]}]}
        """#
        func descriptor(_ id:String, _ title:String, _ action:String) -> String {
            let effect = action == "move" ? "update" : "read"
            return #"""
            {"id":"\#(id)","name":"\#(title)","effects":["\#(effect)"],"availability":["agent"],
             "resources":["source"],"input":{"type":"object","additionalProperties":true},
             "output":{"type":"object","additionalProperties":true},
             "execution":{"adapter":"host","capability":"file","action":"\#(action)","version":1,"profile":{"id":"\#(id)"}}}
            """#
        }
        let operations = [descriptor("files","List selected files","list"),
                          descriptor("duplicates","Check duplicate files","read"),
                          descriptor("rename","Preview a rename rule","read"),
                          descriptor("move","Propose moves","move")]
        let connector = #"{"resources":[{"id":"source","type":"directory"}],"operations":[\#(operations.joined(separator:","))]}"#
        let skill = "---\nname: organize\ndescription: Review files\n---\nCheck duplicates and rename only on request."
        return LocalImport(source:"test",files:["component.json":Data(manifest.utf8),
            "connector/files.json":Data(connector.utf8),"skills/organize/SKILL.md":Data(skill.utf8)])
    }

    enum Scenario: CaseIterable { case pair, fullBatch, reject, revoke, replaced }

    @Test(arguments:Scenario.allCases) func checkDuplicatesAndMove(_ scenario:Scenario) async throws {
        let count = scenario == .fullBatch ? 32 : 2
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let library = try await ReviewTestLibrary(root:f.root,store:store)
        let model = try #require(await store.snapshot().app.models.first { $0.kind == .mlx && $0.downloadAvailable == true })
        let registry = ComponentRegistry(workspace:f.service.host.directory,testImports:true)
        let area = try #require(f.chat.areaID)
        let package = try archive()
        let folder = f.root.appending(path:"Input")
        let output = f.root.appending(path:"Result")
        for root in [folder,output,registry.data] { try LocalImport.makeDirectory(root) }
        let names = (0..<count).map { String(format:"A-%03d.txt",$0) }
        let renamed = (0..<count).map { String(format:"Week-%03d.txt",$0+7) }
        for name in names { try Data("same".utf8).write(to:folder.appending(path:name)) }
        let (connector,skill) = try await store.update { state in
            var devices = DeviceBoard()
            devices.host = f.owner
            devices.profiles = [DeviceProfile(f.owner, alias:"Isolated Mac")]
            state.devices = devices
            state.contextRevision = 0
            try registry.install(package,state:&state)
            let id = try #require(state.installed?.keys.first)
            try registry.verifyContents(try #require(state.installed?[id]))
            state.components.areaMembers = [area:[id]]
            func stage(_ root: URL,_ actions:Set<String>) throws -> CJ {
                let grant = ComponentFileGrant(pin:try ComponentFilePin.choose(root,directory:true), actions:actions,
                    resource:"source",installation:id,area:area,entry:"files",binding:nil)
                let key = UUID()
                try JSONEncoder().encode(grant).write(to:registry.data.appending(path:key.uuidString+".file-grant"))
                return .id(key)
            }
            let ops = ["files","duplicates","move","rename"]
            try state.saveBinding(.object(["installation":.string(id),"area":.id(area),"kind":.string("connector"),
                "entry":.string("files"),"resources":.array([.string("source")]),
                "fileTokens":.object(["source":try stage(folder,["list","read","move"]),"output":try stage(output,["create"])]),
                "operations":.array(ops.map(CJ.string))]),registry:registry)
            let source = try #require(state.bindings?.last)
            try state.saveBinding(.object(["installation":.string(id),"area":.id(area),"kind":.string("skill"),
                "entry":.string("organize"),"connector":.id(source.id)]),registry:registry)
            return (source,try #require(state.bindings?.last))
        }
        var choice = TurnSelection(revision:await store.snapshot().contextRevision ?? 0)
        choice.lookup = true
        choice.modelID = model.id
        choice.skill = skill.id
        choice.approved = [connector.id]
        let chat = Chat(title:"Review",role:.task,areaID:area)
        try await store.update { $0.app.chats.append(chat) }
        let message = "On the workspace host, check for duplicates and rename all \(count) files in order to Week-007.txt onwards in the output folder."
        let input = NewMessage(text:message,modelID:model.id,approveCloud:false,cloudPreferenceRevision:nil,
            computerObservation:nil,attachments:nil,toolkitResourceID:nil,toolkitMailAccountID:nil,selection:choice)
        _ = try await f.service.message(in:chat.id,input:input,deviceID:f.owner)
        let claim = try #require(try await store.claimQueuedReply())
        let calls = Mutex(0)
        let client = ModelClient(exchange:{ _ in throw ModelExecutionError.unavailable },
            exchangeLines:{ _, _ in throw ModelExecutionError.unavailable },
            localGenerate:{ request, _, _ in
                #expect(request.provider == .mlx && request.apiKey == nil && request.context.localOnly)
                let call = calls.withLock { $0 += 1; return $0 }
                let text = request.context.blocks.map(\.text).joined(separator:"\n")
                #expect(!text.contains(folder.path) && !text.contains(output.path))
                let lines = text.components(separatedBy:"\n")
                let offers = request.context.blocks.flatMap { $0.offers ?? [] }
                func tool(_ title:String, change:Bool = false) throws -> ContextBlock.Offer {
                    let matches = offers.filter { $0.name.contains(" · " + title + " [") }
                    try #require(matches.count == 1, "Expected a single offer for \(title) in frame \(call)")
                    let offer = try #require(matches.first)
                    try #require(offer.op == (change ? "invoke_operation" : "read_operation"))
                    return offer
                }
                func invoke(_ title:String, _ args:CJ, change:Bool = false) throws -> CJ {
                    let offer = try tool(title, change:change)
                    return .object(["op":.string(offer.op),"handle":.string(offer.handle),"input":args])
                }
                func result(_ title:String) throws -> CJ {
                    let prefix = try tool(title).handle + " result "
                    let sizes = lines.filter { $0.contains(" result ") }.map { $0.utf8.count }
                    let row = try #require(lines.first { $0.hasPrefix(prefix) },
                        "Missing \(title) at step \(call). File result bytes \(sizes). Folded \(text.contains("lookup details folded")).")
                    return try JSONDecoder().decode(CJ.self,from:Data(row.dropFirst(prefix.count).utf8))
                }
                let ops: [CJ]
                switch call {
                case 1:
                    ops = [try invoke("List selected files",.object([:]))]
                case 2:
                    let list = try result("List selected files")
                    #expect(list["items"]?.list.compactMap { $0["name"]?.stringValue } == names)
                    let tokens = try #require(list["items"]?.list.compactMap { $0["handle"] })
                    #expect(tokens.count == count && tokens.allSatisfy { $0.text.count < 16 })
                    let selection = try count == 2 ? CJ.array(tokens) : #require(list["handles"])
                    ops = [try invoke("Check duplicate files",.object(["handles":selection])),
                           try invoke("Preview a rename rule",.object(["handles":selection,"directory":try #require(list["directory"]),
                            "prefix":.string("Week-"),"suffix":.string(""),"start":.int(7)]))]
                case 3:
                    let duplicates = try result("Check duplicate files")
                    #expect(duplicates["items"]?.list.filter { $0["status"] == .string("verified") }.count == count)
                    let preview = try result("Preview a rename rule")
                    #expect(preview["items"]?.list.compactMap { $0["name"]?.stringValue } == renamed)
                    ops = [try invoke("Propose moves",.object(["items":try #require(preview["proposals"])]),change:true)]
                case 4:
                    // Approval resumes planning. Only the answer frame carries the full receipt.
                    let catalog = try #require(request.context.blocks.first { $0.label.contains("catalog") })
                    #expect(catalog.text.contains("Verified receipt") && catalog.text.contains("Propose moves"))
                    return ModelOutput(text:#"{"action":"answer"}"#,inputTokens:10,outputTokens:1)
                default:
                    let receipt = try #require(request.context.blocks.first { $0.label.contains("Verified receipt") })
                    let value = try JSONDecoder().decode(CJ.self,from:Data(receipt.text.utf8))
                    #expect(value["items"]?.list.filter { $0["status"] == .string("ok") }.count == count)
                    #expect(value["items"]?.list.compactMap { $0["name"]?.stringValue } == renamed)
                    #expect(text.range(of:"f[0-9]+-[0-9A-Fa-f]{8}",options:.regularExpression) == nil)
                    return ModelOutput(text:"Verified moves.",inputTokens:10,outputTokens:1)
                }
                let bytes = try JSONEncoder.sortedComponent(.object(["requests":.array(ops)]))
                #expect(bytes.count < 512)
                return ModelOutput(text:String(decoding:bytes,as:UTF8.self),inputTokens:10,outputTokens:1)
            })
        let gateway = ModelGateway(host:f.service.host,store:store,chatGPT:f.service.chatGPT,localModels:library.library,client:client)
        func run(_ claim:ClaimedReply) async -> WorkStatus {
            await AgentRuntime(claim,gateway:gateway,notifications:ReplyNotifications(),registry:registry).run()
        }
        let status = await run(claim)
        let paused = await store.snapshot()
        try #require(status == .waiting && paused.runs.first?.error == "componentApproval", "\(paused.runs.first?.error ?? "unknown")")
        #expect(try FileManager.default.contentsOfDirectory(atPath:output.path).isEmpty)
        let detail = try await f.service.operationDetails(claim.run.id,device:f.owner)
        let row = try #require(detail.componentReview)
        #expect(row["review"]?["operation"] == .string("move"))
        let arguments = try #require(row["review"]?["arguments"]?.stringValue)
        #expect((names + renamed).allSatisfy { arguments.contains($0) })
        let decision = OperationDecision(id:try row.identifier("operationID"),fingerprint:try row.field("digest"),
            sequence:try #require(detail.sequence),approve:scenario != .reject)
        let previews = paused.agentReceipts(claim.run.id).compactMap { $0.1["preview"]?.stringValue }
        #expect(previews.count == 3)
        #expect(previews.allSatisfy { !$0.contains("\"handle\"") && !$0.contains("\"proposals\"") && !$0.contains("\"directory\"") })
        try #require(detail.originDevice == f.owner && detail.executionDevice == f.owner)
        let retired = try await f.service.pair(code:f.service.host.createInvite(),name:"Retired").deviceID
        let prior = try await f.service.operationDetails(claim.run.id,device:retired)
        try #require(prior.componentReview == row)
        _ = try await f.service.revoke(retired,deviceID:f.owner)
        await #expect {
            _ = try await f.service.operationDetails(claim.run.id,device:retired)
        } throws: { ($0 as? Abort)?.status == .unauthorized }
        await #expect {
            _ = try await f.service.decide(claim.run.id,input:decision,device:retired)
        } throws: { ($0 as? Abort)?.status == .unauthorized }
        if scenario == .revoke {
            try await store.update { $0.detach([connector.id]) }
            await #expect(throws:(any Error).self) { try await f.service.decide(claim.run.id,input:decision,device:f.owner) }
            #expect(try FileManager.default.contentsOfDirectory(atPath:output.path).isEmpty)
            return
        }
        try await decideFromPeer(f.service,task:claim.run.id,proposal:detail,decision:decision,origin:f.owner,peer:f.peer)
        #expect(try FileManager.default.contentsOfDirectory(atPath:output.path).isEmpty)
        if scenario == .reject {
            #expect(await store.snapshot().runs.first?.status == .cancelled)
            #expect(try FileManager.default.contentsOfDirectory(atPath:output.path).isEmpty)
            return
        }
        if scenario == .replaced {
            try Data("new".utf8).write(to:folder.appending(path:names[0]),options:.atomic)
        }
        let resumed = try #require(try await store.claimQueuedReply())
        try #require(resumed.run.id == claim.run.id)
        let done = await run(resumed)
        let final = await store.snapshot()
        if scenario == .replaced {
            #expect(done != .completed)
            #expect(try FileManager.default.contentsOfDirectory(atPath:output.path).isEmpty)
            #expect(try Data(contentsOf:folder.appending(path:names[0])) == Data("new".utf8))
            #expect(calls.withLock { $0 } == 3)
            return
        }
        try #require(done == .completed,"\(final.runs.first?.error ?? "unknown")")
        #expect(calls.withLock { $0 } == 5)
        #expect(try await store.claimQueuedReply() == nil)
        let moves = final.agentReceipts(claim.run.id).filter { $0.1["approver"] != nil }
        try #require(moves.count == 1 && moves.first?.0 == decision.id)
        let receipt = moves[0].1
        #expect(receipt["status"] == .string("ok") && receipt["approver"]?.uuid == f.peer)
        #expect(receipt["device"]?.uuid == f.owner && receipt["executionDevice"]?.uuid == f.owner)
        #expect(try FileManager.default.contentsOfDirectory(atPath:output.path).sorted() == renamed)
        #expect(final.agentReceipts(claim.run.id).allSatisfy { $0.1["preview"] == nil && $0.1["evidence"] == nil })
        #expect(try FileManager.default.contentsOfDirectory(atPath:folder.path).isEmpty)
        for name in renamed { #expect(try Data(contentsOf:output.appending(path:name)) == Data("same".utf8)) }
    }
}
#endif
