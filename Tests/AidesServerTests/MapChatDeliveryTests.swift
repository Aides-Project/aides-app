#if DEBUG
import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct MapChatDeliveryTests {
    /// Use a reviewed fixture only. Neither a model service nor Apple Maps is contacted.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_MAPS_FIXTURE"] != nil),
          arguments:["local", "cloud", "noCloud", "wrongDevice"])
    func chatProjectsOnlyOnExplicitOriginRequest(_ mode: String) async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_MAPS_FIXTURE"])
        let package = try LocalImport(at:URL(fileURLWithPath:path))
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let server = try Host(environment:["AIDES_DATA_DIR":root.path])
        let service = try await AidesService(host:server)
        let origin = PairedDevice(name:"Twin"), target = PairedDevice(name:"Twin"), host = PairedDevice(name:"Host")
        let area = Area(name:"Test",icon:.book,sortOrder:0)
        let chat = Chat(title:"Places",role:.task,areaID:area.id)
        let cloud = mode == "cloud" || mode == "noCloud"
        let connection = CloudConnection(method:.openAIKey,isEnabled:true)
        let model = cloud ? ModelProfile(name:"Cloud",kind:.openAI,endpoint:"",model:"fixture",
                                        hasCredential:true,connectionID:connection.id)
                          : ModelProfile(name:"Local",kind:.mock,endpoint:"",model:"context-fixture")
        let registry = ComponentRegistry(workspace:server.directory)
        let binding = try await service.store.update { state in
            state.app.devices += [host,origin,target]
            var board = DeviceBoard()
            board.host = host.id
            board.profiles = [host,origin,target].map { device in
                var profile = DeviceProfile(device.id,alias:device.name,enabled:false)
                profile.verifiedHost = device.id == host.id
                return profile
            }
            state.devices = board
            state.app.areas.append(area)
            state.app.chats = [chat]
            state.app.models = [model]
            if cloud { state.app.cloudConnections = [connection] }
            try registry.install(package,state:&state)
            let key = try #require(state.installed?.keys.first)
            var grant = ComponentBinding(area:area.id,component:key,kind:.connector,entry:"maps")
            grant.eligible = true
            try state.bind(grant)
            let binding = try #require(state.bindings?.last)
            let actions = CJ.array([.string("search")])
            state.components.settings[binding.id] = .object([
                "operations":actions,"resources":.array([.string("apple")]),
                "apple":.object(["profile":.string(MapControl.profile),"actions":actions,"device":.id(target.id),
                                 "grant":.id(UUID()),"resource":.string("opaque-test-source"),
                                 "label":.string("Maps"),"revision":.int(binding.version),"cloud":.bool(mode == "cloud")])])
            state.revise()
            return binding
        }
        let snapshot = await service.store.snapshot()
        let workspace = try #require(snapshot.workspaceID), session = UUID()
        @Sendable func bridge(_ action:AppleBridgeCall.Action, _ ticket:AppleBridgeReply? = nil,
                              result:AppleResult? = nil) async throws -> AppleBridgeReply {
            let caps = AppleCapabilities(os:"fixture",version:"0.8.1",session:.interactive,
                services:[AppleServiceStatus(profile:MapControl.profile,access:.limited,operations:["search"])])
            return try await AppleBroker.shared.receive(AppleBridgeCall(action,workspace:workspace,session:session,
                capabilities:action == .register ? caps : nil,ticket:ticket?.ticket,lease:ticket?.lease,result:result),
                from:target.id,in:service.store)
        }
        _ = try await bridge(.register)
        var choice = TurnSelection(revision:snapshot.contextRevision ?? 0)
        choice.lookup = true
        choice.modelID = model.id
        choice.connectionID = model.connectionID
        choice.credentialRevision = snapshot.app.cloudConnection(for:model)?.credentialRevision
        choice.approved = [binding.id]
        let input = NewMessage(text:"Find a hall",modelID:model.id,approveCloud:cloud,cloudPreferenceRevision:nil,
            computerObservation:nil,attachments:nil,toolkitResourceID:nil,toolkitMailAccountID:nil,
            selection:choice,targetDevice:mode == "wrongDevice" ? origin.id : target.id)
        _ = try await service.message(in:chat.id,input:input,deviceID:origin.id)
        let claim = try #require(try await service.store.claimQueuedReply())
        let task = claim.run.id
        let pin = try #require(await service.store.snapshot().context.requests[task])
        let gateway = OperationGateway(registry:registry)
        func invoke() async throws -> CJ {
            try await gateway.invokeAgent(store:service.store,request:pin,binding:binding,operation:"search",
                input:.object(["query":.string("Hall")]),requestKey:"test")
        }
        if mode == "wrongDevice" || mode == "noCloud" {
            await #expect(throws:(any Error).self) { try await invoke() }
            #expect(try await bridge(.poll).ticket == nil)
            return
        }
        await #expect(throws:ApprovalWait.self) { try await invoke() }
        #expect(try await bridge(.poll).ticket == nil)
        let info = try await service.operationDetails(task,device:host.id)
        let review = try #require(info.componentReview)
        let decision = OperationDecision(id:try review.identifier("operationID"),fingerprint:try review.field("digest"),
            sequence:try #require(info.sequence),approve:true)
        _ = try await service.decide(task,input:decision,device:host.id)
        let resumed = try #require(try await service.store.claimQueuedReply())
        let state = await service.store.snapshot()
        let current = try #require(state.context.requests[task])
        let work = try #require(state.runs.first(where:{ $0.id == task }))
        let context = try ChatContextPreparation.prepare(work:work,model:model,snapshot:state)
        let continuation = Task {
            var turn = try await TurnSession(current,latest:{ await service.store.snapshot() },work:work,
                model:model,registry:registry,base:context,recovering:false,
                componentStore:service.store,componentHost:service.host)
            try await turn.continueActions(latest:{ await service.store.snapshot() })
            return try turn.plan(.reply,model:model)
        }
        defer { continuation.cancel() }
        var pending = try await bridge(.poll)
        for _ in 0..<120 where pending.ticket == nil {
            try await Task.sleep(for:.milliseconds(15))
            pending = try await bridge(.poll)
        }
        try #require(pending.ticket != nil)
        let lease = try await bridge(.claim,pending)
        _ = try await bridge(.check,lease)
        let call = try #require(lease.invocation)
        #expect(call.origin == origin.id && call.target == target.id && call.approver == host.id)
        #expect(call.operation == "search" && call.caller == "agent")
        let result = CJ.object(["items":.array([.object(["name":.string("Test Hall 459"),
            "point":MapPoint(latitude:15.12345,longitude:32.1)!.json,"address":.string("Synthetic Lane")])])])
        _ = try await bridge(.complete,lease,result:AppleResult(value:result))
        let plan = try await continuation.value
        let prompt = try plan.input.reviewableText()
        let serialized = String(decoding:try await service.store.snapshot().workspaceSnapshot(),as:UTF8.self)
        for marker in ["Test Hall 459","15.12345","Synthetic Lane"] {
            #expect(!prompt.contains(marker) && !serialized.contains(marker))
        }
        #expect(!prompt.contains(target.id.uuidString) && !prompt.contains("opaque-test-source"))
        #expect(prompt.contains("temporary Apple Maps card"))
        #expect(try await service.operationDetails(task,device:origin.id,mapVersion:1).mapCard == nil)
        if cloud { return }
        let models = ModelGateway(host:server,store:service.store,chatGPT:service.chatGPT,localModels:service.localModels,
            client:ModelClient(exchange:{ _ in throw ModelExecutionError.unavailable },
                               exchangeLines:{ _,_ in throw ModelExecutionError.unavailable }))
        let response = try await models.invoke(DispatchPolicy(claim:resumed,model:model,plan:plan,registry:registry))
        try await service.store.update { state in
            try state.completeReply(resumed,model:model,result:response,trace:plan.trace)
        }
        #expect(try await service.operationDetails(task,device:origin.id,mapVersion:1).mapCard?["data"] == result)
        #expect(try await service.operationDetails(task,device:origin.id).mapCard == nil)
        for peer in [target,host] {
            #expect(try await service.operationDetails(task,device:peer.id,mapVersion:1).mapCard == nil)
        }
        #expect(try await bridge(.poll).ticket == nil)
    }
}
#endif
