#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct AppleHostFixture: Sendable {
    let service: AidesService
    let origin = PairedDevice(name:"Twin")
    let executor = PairedDevice(name:"Twin")
    let host = PairedDevice(name:"Server")
    let workspace: UUID
    let page: ComponentBinding
    let binding: ComponentBinding
    let session = UUID()
    let grant = UUID()

    init(_ root: URL, files: Bool = false, translation: Bool = false, pages: Bool = false, projects: [UUID] = []) async throws {
        let server = try Host(environment:["AIDES_DATA_DIR":root.path])
        service = try await AidesService(host:server)
        let manifest = #"""
        {"schemaVersion":1,"minAidesVersion":"0.8.1","id":"demo","name":"Demo","version":"1.0.0",
         "connectors":[{"id":"source","name":"Source","entry":"connector/source.json"}],
         "views":[{"id":"panel","name":"Panel","entry":"views/panel.json","requires":["connector:source"]}]}
        """#
        let profile = pages ? "apple.pages" : translation ? "apple.translation" : files ? "apple.files" : "apple.calendar"
        let read = pages ? "templates" : translation ? "translate" : files ? "read" : "list"
        let write = translation ? "download" : "create"
        func descriptor(_ operation:String, _ action:String, _ effects:String) -> String {
            if translation {
                return #"""
                {"id":"\#(operation)","name":"Example","resources":["apple"],"availability":["view"],
                 "execution":{"adapter":"host","capability":"apple","version":1,"profile":{"id":"apple.translation"},"action":"\#(action)"},
                 "effects":[\#(effects)],"input":{"type":"object","additionalProperties":false,
                    "properties":{"source":{"type":"string"},"target":{"type":"string"},"text":{"type":"string"}}},
                 "output":{"type":"object"}}
                """#
            }
            return #"""
            {"id":"\#(operation)","name":"Example","resources":["apple"],"availability":["view"\#(files ? "" : ",\"agent\"")],
             "execution":{"adapter":"host","capability":"apple","version":1,"profile":{"id":"\#(profile)"},"action":"\#(action)"},
             "effects":[\#(effects)],"input":{"type":"object","additionalProperties":false,
                "properties":{"name":{"type":"string"},"text":{"type":"string"},"bytes":{"type":"string"},"resource":{"type":"string"}}},
             "output":{"type":"object","properties":{"ok":{"type":"boolean"}},"required":["ok"]}}
            """#
        }
        let r = descriptor(read,"read",pages ? #""read","execute""# : #""read""#)
        let w = pages ? descriptor(write,"create",#""create","execute""#) :
            translation ? descriptor(write,"execute",#""execute","outbound""#) :
            descriptor(write,"create",files ? #""create""# : #""create","outbound""#)
        let legacy = translation ? #"""
        ,{"id":"oldfile","name":"File","resources":["source"],"availability":["view"],
          "execution":{"adapter":"host","capability":"file","version":1,"profile":{"id":"demo"},"action":"read"},
          "effects":["read"],"input":{"type":"object","properties":{"resource":{"type":"string"}}},
          "output":{"type":"object","properties":{"ok":{"type":"boolean"}},"required":["ok"]}}
        """# : ""
        let legacySource = translation ? #",{"id":"oldfile","operation":"oldfile"}"# : ""
        let connector = #"""
        {"resources":[{"id":"apple","type":"resource"},{"id":"source","type":"directory"}],"operations":[\#(r),\#(w)\#(legacy)]}
        """#
        let sources = pages ? "" : #""dataSources":[{"id":"rows","operation":"\#(read)"}\#(legacySource)],"#
        let view = #"""
        {"title":"Panel",\#(sources)
         "actions":[{"id":"load","operation":"\#(read)"},{"id":"save","operation":"\#(write)"}],
         "layout":[{"type":"button","action":"save"}]}
        """#
        let files = ["component.json":Data(manifest.utf8), "connector/source.json":Data(connector.utf8),
                     "views/panel.json":Data(view.utf8)]
        let registry = ComponentRegistry(workspace:server.directory)
        let area = Area(name:"Test",icon:.book,sortOrder:0)
        (workspace,binding,page) = try await service.store.update { [host,origin,executor,grant] state in
            state.app.devices += [host,origin,executor]
            var board = DeviceBoard()
            board.host = host.id
            board.profiles = [host,origin,executor].map { device in
                var info = DeviceProfile(device.id,alias:device.name,enabled:false)
                info.verifiedHost = device.id == host.id
                return info
            }
            state.devices = board
            state.app.areas.append(area)
            state.app.projects += projects.map { Project(name:"Twin",areaID:area.id,id:$0) }
            try registry.install(LocalImport(source:"test",files:files),state:&state)
            let key = try #require(state.installed?.keys.first)
            try state.bind(ComponentBinding(area:area.id,component:key,kind:.connector,entry:"source"))
            let binding = try #require(state.bindings?.last)
            let operations = CJ.array([.string(read),.string(write)])
            state.components.settings[binding.id] = .object([
                "operations":translation ? .array(operations.list + [.string("oldfile")]) : operations,
                "resources":.array([.string("apple"),.string("source")]),
                "apple":.object(["profile":.string(profile),"actions":operations,"device":.id(executor.id),
                                 "grant":.id(grant),"resource":.string("opaque-device-owned"),
                                 "label":.string("Selected test source"),"revision":.int(binding.version),"cloud":.bool(false)])])
            try state.saveBinding(.object(["installation":.string(key),"area":.id(area.id),"kind":.string("view"),
                "entry":.string("panel"),"connector":.id(binding.id),"projects":.array(projects.map(CJ.id))]),registry:registry)
            return (try #require(state.workspaceID),binding,try #require(state.bindings?.last))
        }
    }

    func send(_ action:String, id:UUID = UUID(), fields: [String:CJ] = [:], device: UUID? = nil) async throws -> CJ {
        var data: [String:CJ] = ["workspaceID":.id(workspace), "hostCapabilities":HostCapability.advertisement,
            "binding":.id(page.id),"version":.int(page.version),"area":.id(page.area)]
        if action == "approve" {
            data["action"] = .string("approve")
            data["approval"] = .id(id)
        } else {
            data["action"] = .string("invoke")
            data["requestID"] = .id(id)
            data["operation"] = .string(action)
            let write = ["create","download"].contains(action)
            data["source"] = .string(write ? "save" : "rows")
            data["readOnly"] = .bool(!write)
            if action == "translate" || action == "download" {
                var input: [String:CJ] = ["source":.string("en"),"target":.string("zh-Hans")]
                if action == "translate" {
                    input["text"] = .string("Good morning!")
                    data["readOnly"] = .bool(false)
                    data["source"] = .string("load")
                }
                data["input"] = .object(input)
            } else {
                data["input"] = .object(["name":.string("Private test input")])
            }
        }
        data.merge(fields) { _,value in value }
        return try await service.invokePage(.object(data),device:device ?? origin.id)
    }

    func receive(_ action: AppleBridgeCall.Action, ticket: AppleBridgeReply? = nil, result: AppleResult? = nil,
                 capabilities: AppleCapabilities? = nil) async throws -> AppleBridgeReply {
        try await AppleBroker.shared.receive(AppleBridgeCall(action, workspace:workspace, session:session,
            capabilities:capabilities,ticket:ticket?.ticket,lease:ticket?.lease,result:result),
            from:executor.id,in:service.store)
    }

    func register(_ mode: AppleSession = .interactive) async throws {
        let profiles = [AppleServiceStatus(profile:"apple.calendar",access:.authorized,operations:["list","create"]),
                        AppleServiceStatus(profile:"apple.translation",access:.authorized,operations:["translate","download"]),
                        AppleServiceStatus(profile:"apple.files",access:.authorized,operations:["read","create"]),
                        AppleServiceStatus(profile:"apple.pages",access:.authorized,operations:["templates","create"])]
        _ = try await receive(.register,capabilities:AppleCapabilities(os:"fixture",version:"0.8.1",session:mode,services:profiles))
    }

    func claim(started: Bool = true) async throws -> AppleBridgeReply {
        for _ in 0..<120 {
            let pending = try await receive(.poll)
            if pending.ticket != nil {
                let lease = try await receive(.claim,ticket:pending)
                if started { _ = try await receive(.check,ticket:lease) }
                return lease
            }
            try await Task.sleep(for:.milliseconds(15))
        }
        throw ComponentAdapterError.unavailable
    }
}

struct AppleHostTests {
    @Test func calendarAndRemindersWarnAboutScopeAndSharedChanges() throws {
        func warning(_ profile: String, _ operation: String, span: String = "this") throws -> String? {
            let route = try #require(AppleRoute.resolve(profile:profile,operation:operation))
            return AppleHost.impact(route,input:.object(["span":.string(span)]))
        }
        #expect(try warning("apple.calendar","update")?.contains("occurrence only") == true)
        #expect(try warning("apple.calendar","delete",span:"future")?.contains("all following") == true)
        #expect(try warning("apple.calendar","create")?.contains("occurrence") == false)
        #expect(try warning("apple.reminders","complete")?.contains("next occurrence") == true)
        #expect(try warning("apple.reminders","delete")?.contains("future occurrences") == true)
        #expect(try warning("apple.reminders","reopen")?.contains("sharing the list") == true)
        #expect(try warning("apple.reminders","list") == nil)
    }

    @Test func pagesReviewMatchesRemoteExecutionAtTheTextLimit() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AppleHostFixture(root, pages:true)
        try await f.register()
        let text = "Synthetic" + String(repeating:"\"", count:65_536 - 9)
        func fields(_ text: String) -> [String:CJ] {
            ["input":.object(["resource":.string("apple"), "name":.string("New.pages"), "text":.string(text)])]
        }
        await #expect(throws:(any Error).self) { try await f.send("create", fields:fields(text + "A")) }
        let id = UUID()
        let prompt = try await f.send("create", id:id, fields:fields(text))
        let inspect = try await f.send("approve", id:id, fields:["inspect":.bool(true)], device:f.host.id)
        #expect(prompt["summary"] == inspect["summary"])
        #expect(prompt["review"] == inspect["review"])
        #expect(try await f.receive(.poll).ticket == nil)
        let digest = try #require(inspect["reviewDigest"])
        let approval = Task { try await f.send("approve", id:id, fields:[
            "allow":.bool(true), "reviewDigest":digest], device:f.host.id) }
        defer { approval.cancel() }
        let lease = try await f.claim()
        let call = try #require(lease.invocation)
        #expect(call.input == .object(["name":.string("New.pages"), "text":.string(text)]))
        let bytes = try JSONEncoder.sortedComponent(call.input)
        let expected = String(decoding:bytes, as:UTF8.self) + "\nSHA-256 " + ComponentAdapterHost.digest(bytes)
        #expect(prompt["review"]?["arguments"] == .string(expected))
        #expect(prompt["summary"]?.text.hasSuffix(expected) == true)
        #expect(call.approver == f.host.id && call.target == f.executor.id)
        _ = try await f.receive(.complete, ticket:lease, result:AppleResult(value:.object(["ok":.bool(true)])))
        #expect(try await approval.value["status"] == .string("ok"))
        let stored = try await f.service.store.snapshot().workspaceSnapshot()
        #expect(!String(decoding:stored, as:UTF8.self).contains("New.pages"))
    }

    @Test func pageApprovalWithThreeDevicesAndNoDurableContent() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AppleHostFixture(root)
        try await f.register()
        let read = Task { try await f.send("list") }
        defer { read.cancel() }
        let check = try await f.claim()
        #expect(check.invocation?.mutation == false)
        #expect(check.invocation?.approver == nil)
        let output = CJ.object(["ok":.bool(true)])
        _ = try await f.receive(.complete,ticket:check,result:AppleResult(value:output))
        #expect(try await read.value["data"] == output)
        let id = UUID()
        let prompt = try await f.send("create",id:id)
        #expect(prompt["status"] == .string("waiting"))
        #expect(prompt["executionDevice"] == .id(f.executor.id))
        #expect(prompt["originDevice"] == .id(f.origin.id))
        #expect(prompt["review"]?["appleNotice"]?.text.contains("notify people") == true)
        #expect(prompt["summary"]?.text.contains("may sync to other devices") == true)
        #expect(prompt["review"]?["resources"]?.strings == ["Selected test source"])
        #expect(prompt["summary"]?.text.contains("Selected test source") == true)
        #expect(prompt["summary"]?.text.contains("Private test input") == true)
        #expect(prompt["summary"]?.text.contains("opaque-device-owned") == false)
        #expect(try await f.receive(.poll).ticket == nil)
        let pending = await f.service.store.snapshot()
        let text = try String(decoding:pending.workspaceSnapshot(),as:UTF8.self)
        #expect(!text.contains("Private test input"))
        #expect(pending.components.receipts[id]?["payload"] == nil)
        let info = try await f.send("approve",id:id,fields:["inspect":.bool(true)],device:f.host.id)
        #expect(info["summary"] == prompt["summary"])
        await #expect(throws:(any Error).self) {
            try await f.send("approve",id:id,fields:["allow":.bool(true)],device:f.host.id)
        }
        let approval = Task { try await f.send("approve",id:id,fields:["allow":.bool(true),
            "reviewDigest":info["reviewDigest"] ?? .null],device:f.host.id) }
        defer { approval.cancel() }
        let lease = try await f.claim()
        let call = try #require(lease.invocation)
        #expect(call.mutation && !call.authorization)
        #expect(call.origin == f.origin.id && call.host == f.host.id)
        #expect(call.approver == f.host.id && call.target == f.executor.id)
        #expect(call.resource == "opaque-device-owned")
        #expect(call.binding == f.binding.id && call.generation == f.binding.generation)
        #expect(call.component == "demo" && call.installation.uuidString == f.binding.component)
        #expect(call.operation == "create" && call.caller == "view")
        await #expect(throws:(any Error).self) { try await f.send("approve",id:id,fields:["allow":.bool(true)]) }
        #expect(try await f.send("create",id:id)["status"] == .string("unknown"))
        _ = try await f.receive(.complete,ticket:lease,result:AppleResult(value:output))
        #expect(try await approval.value == .object(["status":.string("ok")]))
        let picked = try await f.send("approve",id:id,fields:["pickup":.bool(true)])
        #expect(picked["data"] == output)
        #expect(try await f.send("approve",id:id,fields:["pickup":.bool(true)])["data"] == nil)
        #expect(try await f.send("create",id:id)["status"] == .string("ok"))
        #expect(try await f.receive(.poll).ticket == nil)
        let final = await f.service.store.snapshot()
        #expect(final.context.appleReviews[id] == nil)
        #expect(final.components.receipts[id]?["approver"] == .id(f.host.id))
        #expect(final.components.receipts[id]?["executionDevice"] == .id(f.executor.id))
    }
}
#endif

#if DEBUG
extension AppleHostTests {
    @Test func staleBindingWrongWorkspaceAndProjectNeverDispatch() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AppleHostFixture(root)
        try await f.register()
        let invalid: [[String:CJ]] = [
            ["workspaceID":.id(UUID())], ["project":.id(UUID())], ["readOnly":.bool(true)],
            ["source":.string("other")], ["hostCapabilities":.object([:])],
            ["input":.object(["device":.id(f.origin.id)])], ["input":.object(["resource":.string("other")])]
        ]
        for fields in invalid {
            await #expect(throws:(any Error).self) { try await f.send("create",fields:fields) }
        }
        let request = UUID()
        _ = try await f.send("create",id:request)
        try await f.service.store.update { state in
            var settings = try #require(state.components.settings[f.binding.id]?.objectValue)
            var source = try #require(settings["apple"]?.objectValue)
            source["grant"] = .id(UUID())
            settings["apple"] = .object(source)
            state.components.settings[f.binding.id] = .object(settings)
        }
        await #expect(throws:(any Error).self) { try await f.send("approve",id:request,fields:["allow":.bool(true)]) }
        #expect(try await f.receive(.poll).ticket == nil)
        try await f.service.store.update { state in
            var disabled = try state.activeBinding(f.binding.id)
            disabled.enabled = false
            try state.bind(disabled)
        }
        await #expect(throws:(any Error).self) { try await f.send("list") }
        #expect(try await f.receive(.poll).ticket == nil)
    }

    @Test func failuresAndInterruptionsHaveNarrowNonReplayableReceipts() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AppleHostFixture(root)
        #expect(try await f.send("list") == AppleFailure.offline.response)
        try await f.register(.locked)
        #expect(try await f.send("list") == AppleFailure.locked.response)
        try await f.register()
        // Once a write has started a transport failure is not proof of
        // non-delivery. Approval, retry and pickup must agree on this.
        let outcomes: [(AppleFailure,Bool,AppleFailure)] = [
            (.partial,true,.partial), (.unknown,true,.unknown), (.conflict,true,.conflict), (.cancelled,true,.cancelled),
            (.timeout,false,.timeout), (.revoked,false,.revoked), (.offline,false,.offline),
            (.timeout,true,.unknown), (.revoked,true,.unknown), (.offline,true,.unknown)
        ]
        for (reason,started,expected) in outcomes {
            let key = UUID()
            _ = try await f.send("create",id:key)
            let approval = Task { try await f.send("approve",id:key,fields:["allow":.bool(true)]) }
            defer { approval.cancel() }
            let lease = try await f.claim(started:started)
            _ = try await f.receive(.complete,ticket:lease,result:AppleResult(failure:reason))
            let first = try await approval.value
            let duplicate = try await f.send("create",id:key)
            let pickup = try await f.send("approve",id:key,fields:["pickup":.bool(true)])
            #expect(first == expected.response)
            #expect(duplicate == expected.response)
            #expect(pickup == expected.response)
            #expect(try await f.receive(.poll).ticket == nil)
        }
        let key = UUID()
        _ = try await f.send("create",id:key)
        let approval = Task { try await f.send("approve",id:key,fields:["allow":.bool(true)]) }
        defer { approval.cancel() }
        let lease = try await f.claim()
        try await f.service.store.update { $0.rotateComponentEpoch(f.binding.component, in: UUID()) }
        _ = try await f.receive(.check,ticket:lease)
        try await f.service.store.update { $0.components.settings[f.binding.id] = nil }
        await #expect(throws:(any Error).self) {
            try await f.receive(.complete,ticket:lease,result:AppleResult(value:.object(["ok":.bool(true)])))
        }
        #expect(try await approval.value == AppleFailure.unknown.response)
        #expect(await f.service.store.snapshot().components.receipts[key]?["status"] == .string("unknown"))
    }

    @Test func interruptedReviewsExpireAndDispatchedEffectsCannotReenter() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AppleHostFixture(root)
        let key = UUID()
        _ = try await f.send("create",id:key)
        var state = await f.service.store.snapshot()
        state.context.appleReviews = [:]
        state.recoverChatQueue()
        #expect(state.components.receipts[key]?["status"] == .string("denied"))
        var fields = try #require(state.components.receipts[key]?.objectValue)
        fields["status"] = .string("dispatching")
        state.components.receipts[key] = .object(fields)
        state.recoverChatQueue()
        #expect(state.components.receipts[key]?["status"] == .string("unknown"))
    }

    @Test func rawFileOperationsRequireAnIndependentTransferPlan() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AppleHostFixture(root,files:true)
        try await f.register()
        await #expect(throws:(any Error).self) { try await f.send("read") }
        await #expect(throws:(any Error).self) { try await f.send("create") }
        let data = Data(repeating:0xff,count:192 << 10)
        let payload = CJ.object(["bytes":.string(data.base64EncodedString())])
        let oversized = CJ.object(["bytes":.string((data + Data([0xff])).base64EncodedString())])
        @Sendable func transfer(_ name:String, allowed: Bool, input: CJ = .object([:])) async throws -> CJ {
            try await f.service.transferAppleFile(id:UUID(), page:f.page, binding:f.binding, device:f.origin.id,
                approver:f.host.id, project:nil, operation:name, input:input) { state in
                guard allowed, state.workspaceID == f.workspace else { throw ComponentAdapterError.denied }
            }
        }
        await #expect(throws:(any Error).self) { try await transfer("create",allowed:false) }
        await #expect(throws:ComponentAdapterError.invalid) {
            try await transfer("create",allowed:true,input:oversized)
        }
        for name in ["read","create"] {
            let input = name == "create" ? payload : CJ.object([:])
            let work = Task { try await transfer(name,allowed:true,input:input) }
            defer { work.cancel() }
            let lease = try await f.claim()
            #expect(lease.invocation?.approver == f.host.id)
            #expect(lease.invocation?.operation == name)
            #expect(lease.invocation?.input == input)
            _ = try await f.receive(.complete,ticket:lease,result:AppleResult(value:.object(["ok":.bool(true)])))
            #expect(try await work.value["ok"] == .bool(true))
        }
    }
}
#endif

#if DEBUG
extension AppleHostTests {
    @Test(arguments:["local","wrongTarget","cloud","noCloud"])
    func chatRequiresTheBoundDeviceAndSeparateCloudConsent(_ mode:String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AppleHostFixture(root)
        try await f.register()
        let service = f.service
        let cloud = mode == "cloud" || mode == "noCloud"
        let connection = CloudConnection(method:.openAIKey,isEnabled:true)
        let model = cloud ? ModelProfile(name:"Cloud",kind:.openAI,endpoint:"",model:"fixture",
                                        hasCredential:true,connectionID:connection.id)
                          : ModelProfile(name:"Local",kind:.mock,endpoint:"",model:"context-fixture")
        let chat = Chat(title:"Test",role:.task,areaID:f.binding.area)
        let binding = try await service.store.update { state in
            state.app.chats = [chat]
            state.app.models = [model]
            if cloud { state.app.cloudConnections = [connection] }
            let index = try #require(state.bindings?.firstIndex(where:{ $0.id == f.binding.id }))
            state.bindings?[index].eligible = true
            var settings = try #require(state.components.settings[f.binding.id]?.objectValue)
            var source = try #require(settings["apple"]?.objectValue)
            source["cloud"] = .bool(mode == "cloud")
            settings["apple"] = .object(source)
            state.components.settings[f.binding.id] = .object(settings)
            state.revise()
            return try state.activeBinding(f.binding.id)
        }
        let snapshot = await service.store.snapshot()
        var choice = TurnSelection(revision:snapshot.contextRevision ?? 0)
        choice.lookup = true
        choice.modelID = model.id
        choice.connectionID = model.connectionID
        choice.credentialRevision = snapshot.app.cloudConnection(for:model)?.credentialRevision
        choice.approved = [binding.id]
        let input = NewMessage(text:"Check the selected calendar", modelID:model.id, approveCloud:cloud,
            cloudPreferenceRevision:nil, computerObservation:nil, attachments:nil, toolkitResourceID:nil,
            toolkitMailAccountID:nil, selection:choice, targetDevice:mode == "wrongTarget" ? f.origin.id : f.executor.id)
        _ = try await service.message(in:chat.id,input:input,deviceID:f.origin.id)
        let claim = try #require(try await service.store.claimQueuedReply())
        let pin = try #require(await service.store.snapshot().context.requests[claim.run.id])
        let gateway = OperationGateway(registry:ComponentRegistry(workspace:service.host.directory))
        let result = Task { try await gateway.invokeAgent(store:service.store,request:pin,
            binding:binding,operation:"list",input:.object([:])) }
        defer { result.cancel() }
        if mode == "wrongTarget" || mode == "noCloud" {
            await #expect(throws:(any Error).self) { try await result.value }
            #expect(try await f.receive(.poll).ticket == nil)
            return
        }
        let lease = try await f.claim()
        #expect(lease.invocation?.caller == "agent")
        #expect(lease.invocation?.target == f.executor.id)
        let output = CJ.object(["ok":.bool(true)])
        _ = try await f.receive(.complete,ticket:lease,result:AppleResult(value:output))
        #expect(try await result.value == output)
        await #expect(throws:ApprovalWait.self) {
            try await gateway.invokeAgent(store:service.store,request:pin,binding:binding,operation:"create",
                input:.object(["name":.string("Private event proposal")]),requestKey:"proposal")
        }
        #expect(try await f.receive(.poll).ticket == nil)
        let info = try await service.operationDetails(pin.taskID,device:f.host.id)
        #expect(info.executionDevice == f.executor.id)
        let review = try #require(info.componentReview)
        let decision = OperationDecision(id:try review.identifier("operationID"),fingerprint:try review.field("digest"),
            sequence:try #require(info.sequence),approve:true)
        let before = await service.store.snapshot()
        #expect(!String(decoding:try before.workspaceSnapshot(),as:UTF8.self).contains("Private event proposal"))
        _ = try await service.decide(pin.taskID,input:decision,device:f.host.id)
        let next = try #require(try await service.store.claimQueuedReply())
        let resumed = await service.store.snapshot()
        let current = try #require(resumed.context.requests[next.run.id])
        let work = try #require(resumed.runs.first(where:{ $0.id == next.run.id }))
        let context = try ChatContextPreparation.prepare(work:work, model:model, snapshot:resumed)
        let continuation = Task {
            var turn = try await TurnSession(current,latest:{ await service.store.snapshot() },work:work,
                model:model, registry:gateway.registry, base:context, recovering:false,
                componentStore:service.store, componentHost:service.host)
            try await turn.continueActions(latest:{ await service.store.snapshot() })
            return try turn.plan(.reply,model:model).input.reviewableText()
        }
        defer { continuation.cancel() }
        let write = try await f.claim()
        #expect(write.invocation?.approver == f.host.id)
        #expect(write.invocation?.mutation == true)
        _ = try await f.receive(.complete,ticket:write,result:AppleResult(value:output))
        let prompt = try await continuation.value
        #expect(!prompt.contains("opaque-device-owned"))
        #expect(!prompt.contains(f.executor.id.uuidString))
        let final = await service.store.snapshot()
        let row = try #require(final.components.receipts[decision.id])
        #expect(row["status"] == .string("ok"))
        #expect(row["evidence"] == nil && row["payload"] == nil)
        var finished = final
        #expect(finished.context.appleReviews[decision.id] != nil)
        finished.finishAgentReceipts(pin.taskID)
        #expect(finished.context.appleReviews[decision.id] == nil)
    }
}
#endif

#if DEBUG
extension AppleHostTests {
    @Test func translationRejectsInvalidSelectionsBeforeDispatchAndChecksEveryReply() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AppleHostFixture(root,translation:true)
        try await f.register()
        let pair: [String:CJ] = ["source":.string("en"),"target":.string("zh-Hans")]
        func passage(_ value:String) -> CJ { .object(pair.merging(["text":.string(value)]) { _,v in v }) }
        let limit = String(repeating:"选",count:4096)
        for invalid in [passage(limit + "a"), passage(" "), passage("a\0b"),
                        .object(["source":.string("auto"),"target":.string("fr"),"text":.string("Hello")])] {
            await #expect(throws:(any Error).self) { try await f.send("translate",fields:["input":invalid]) }
        }
        await #expect(throws:(any Error).self) { try await f.send("download",fields:["input":passage("secret")]) }
        await #expect(throws:(any Error).self) {
            try await f.send("translate",fields:["readOnly":.bool(true),"source":.string("rows")])
        }
        #expect(try await f.receive(.poll).ticket == nil)
        let input = passage(limit)
        for (target,text,accepted) in [("fr","Bonjour",false),("zh-Hans"," ",false),
            ("zh-Hans",String(repeating:"选",count:21846),false),("zh-Hans","早上好！",true)] {
            let read = Task { try? await f.send("translate",fields:["input":input]) }
            defer { read.cancel() }
            let lease = try await f.claim()
            #expect(lease.invocation?.input == input)
            let result = CJ.object(["source":.string("en"),"target":.string(target),"engine":.string("apple"),
                "status":.string("installed"),"text":.string(text)])
            _ = try await f.receive(.complete,ticket:lease,result:AppleResult(value:result))
            let reply = await read.value
            #expect((reply?["status"] == .string("ok")) == accepted)
            #expect(reply?["data"] == (accepted ? result : nil))
        }
        #expect(try await f.receive(.poll).ticket == nil)
    }

    @Test func closingTranslationRetiresOnlyItsReadEvenIfCancellationArrivesFirst() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AppleHostFixture(root,translation:true)
        try await f.register()
        let cancel: [String:CJ] = ["cancel":.bool(true),"appleOperation":.string("translate")]
        let early = UUID()
        #expect(try await f.send("approve",id:early,fields:cancel) == AppleFailure.cancelled.response)
        #expect(try await f.send("translate",id:early) == AppleFailure.cancelled.response)
        #expect(try await f.receive(.poll).ticket == nil)

        let key = UUID()
        let read = Task { try await f.send("translate",id:key) }
        defer { read.cancel() }
        let lease = try await f.claim()
        await #expect(throws:(any Error).self) {
            try await f.send("approve",id:key,fields:cancel,device:f.host.id)
        }
        await #expect(throws:(any Error).self) {
            try await f.send("approve",id:key,fields:["cancel":.bool(true),"appleOperation":.string("download")])
        }
        await #expect(throws:(any Error).self) {
            try await f.send("approve",id:key,fields:cancel.merging(["allow":.bool(true)]) { _,new in new })
        }
        let other = Task { try await f.send("translate") }
        defer { other.cancel() }
        let unrelated = try await f.claim()
        #expect(try await f.send("approve",id:key,fields:cancel) == AppleFailure.cancelled.response)
        await #expect(throws:(any Error).self) { try await f.receive(.check,ticket:lease) }
        await #expect(throws:(any Error).self) {
            try await f.receive(.complete,ticket:lease,result:AppleResult(value:.object(["ok":.bool(true)])))
        }
        #expect(try await read.value == AppleFailure.cancelled.response)
        _ = try await f.receive(.complete,ticket:unrelated,result:AppleResult(value:.object([
            "source":.string("en"),"target":.string("zh-Hans"),"engine":.string("apple"),
            "status":.string("installed"),"text":.string("早上好！")])))
        #expect(try await other.value["status"] == .string("ok"))
    }

    @Test(arguments:[false,true])
    func cancellingDownloadRetiresLeaseAndCannotObscurePossibleEffects(_ started: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AppleHostFixture(root,translation:true)
        try await f.register()
        let cancel: [String:CJ] = ["cancel":.bool(true),"appleOperation":.string("download")]
        let key = UUID()
        _ = try await f.send("download",id:key)
        await #expect(throws:(any Error).self) { try await f.send("approve",id:key,fields:cancel) }
        let approval = Task { try await f.send("approve",id:key,fields:["allow":.bool(true)]) }
        defer { approval.cancel() }
        let lease = try await f.claim(started:started)
        await #expect(throws:(any Error).self) {
            try await f.send("approve",id:key,fields:cancel,device:f.host.id)
        }
        let expected = started ? AppleFailure.unknown.response : AppleFailure.cancelled.response
        #expect(try await f.send("approve",id:key,fields:cancel) == expected)
        await #expect(throws:(any Error).self) { try await f.receive(.check,ticket:lease) }
        #expect(try await approval.value == expected)
        #expect(try await f.send("approve",id:key,fields:cancel) == expected)
        #expect(try await f.send("download",id:key) == expected)
        #expect(try await f.receive(.poll).ticket == nil)
    }
}
#endif

#if DEBUG
extension AppleHostTests {
    @Test func mixedConnectorKeepsOldFileSelectorWithoutBorrowingAppleSource() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AppleHostFixture(root,translation:true)
        let delivery = ComponentDelivery(testHostHandler:{ request in
            try await request.check()
            #expect(request.capability == "file" && request.selector == "source")
            return .object(["ok":.bool(true)])
        })
        func read(_ resource:String?) async throws -> CJ {
            let input: CJ = resource.map { .object(["resource":.string($0)]) } ?? .object([:])
            return try await f.service.invokePage(.object([
                "workspaceID":.id(f.workspace),"action":.string("invoke"),"area":.id(f.page.area),
                "version":.int(f.page.version),"binding":.id(f.page.id),"operation":.string("oldfile"),
                "source":.string("oldfile"),"requestID":.id(UUID()),"input":input,"readOnly":.bool(true),
                "hostCapabilities":HostCapability.advertisement
            ]),device:f.origin.id,delivery:delivery)
        }
        #expect(try await read(nil)["data"]?["ok"] == .bool(true))
        #expect(try await read("source")["data"]?["ok"] == .bool(true))
        await #expect(throws:(any Error).self) { try await read("apple") }
        await #expect(throws:(any Error).self) { try await read("missing") }
        try await f.service.store.update { state in
            var settings = try #require(state.components.settings[f.binding.id]?.objectValue)
            settings["resources"] = .array([.string("source"),.string("other"),.string("apple")])
            state.components.settings[f.binding.id] = .object(settings)
        }
        await #expect(throws:(any Error).self) { try await read(nil) }
        #expect(AppleSourceGrant.ordinaryResources(.object(["resources":.array([.string("apple")])])) == ["apple"])
    }
}
#endif
