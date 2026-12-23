#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

private struct CopyPeer: Sendable {
    let workspace, target: UUID
    let service: AidesService
    let session = UUID()

    static func attach(to f: FileSaveFixture) async throws -> Self {
        let target = PairedDevice(name:"Test Mac")
        let manifest = #"""
        {"schemaVersion":1,"minAidesVersion":"0.8.1","id":"testfiles","name":"Test","version":"1.0.0",
         "connectors":[{"id":"files","name":"Files","entry":"connector/files.json"}],
         "views":[{"id":"panel","name":"Panel","entry":"views/panel.json","requires":["connector:files"]}]}
        """#
        let names = ["browse","details","read","create"]
        let descriptors = names.map { name in
            let action = name == "create" ? "create" : "read"
            return #"""
            {"id":"\#(name)","name":"Test","resources":["apple"],"availability":["view"],
             "execution":{"adapter":"host","capability":"apple","version":1,"profile":{"id":"apple.files"},"action":"\#(action)"},
             "effects":["\#(action)"],"input":{"type":"object","additionalProperties":false,"properties":{
             "id":{"type":"string"},"folder":{"type":"string"},"offset":{"type":"integer"},"query":{"type":"string"},
             "name":{"type":"string"},"bytes":{"type":"string"},"digest":{"type":"string"},"version":{"type":"string"},"limit":{"type":"integer"}}},
             "output":{"type":"object","additionalProperties":true}}
            """#
        }.joined(separator:",")
        let connector = #"{"resources":[{"id":"apple","type":"resource"}],"operations":[\#(descriptors)]}"#
        let page = #"""
        {"title":"Panel","dataSources":[{"id":"rows","operation":"browse"}],
         "actions":[{"id":"inspect","operation":"details"},{"id":"get","operation":"read"},{"id":"put","operation":"create"}],
         "layout":[{"type":"text","text":"Files"}]}
        """#
        let package = LocalImport(source:"test",files:["component.json":Data(manifest.utf8),
            "connector/files.json":Data(connector.utf8),"views/panel.json":Data(page.utf8)])
        let registry = ComponentRegistry(workspace:f.service.host.directory)
        let workspace = try await f.service.store.update { state in
            state.app.devices.append(target)
            state.devices?.profiles.append(DeviceProfile(target.id,alias:"Test Mac",enabled:false))
            try registry.install(package,state:&state)
            let id = try #require(state.installed?.first { $0.value.manifest.id == "testfiles" }?.key)
            try state.bind(.init(area:f.page.area,component:id,kind:.connector,entry:"files"))
            let binding = try #require(state.bindings?.last)
            let actions = CJ.array(names.map(CJ.string))
            state.components.settings[binding.id] = .object([
                "resources":.array([.string("apple")]),"operations":actions,
                "apple":.object(["profile":.string("apple.files"),"device":.id(target.id),"grant":.id(UUID()),
                    "resource":.string("opaque-root"),"revision":.int(binding.version),"cloud":.bool(false),
                    "label":.string("Selected folder"),"actions":actions])])
            try state.saveBinding(.object(["installation":.string(id),"area":.id(f.page.area),"kind":.string("view"),
                "entry":.string("panel"),"connector":.id(binding.id)]),registry:registry)
            return try #require(state.workspaceID)
        }
        let peer = Self(workspace:workspace,target:target.id,service:f.service)
        let caps = AppleCapabilities(os:"test",version:"0.8.1",session:.interactive,services:[
            .init(profile:"apple.files",access:.limited,operations:names)])
        _ = try await peer.send(.register,capabilities:caps)
        return peer
    }

    @discardableResult
    func send(_ action: AppleBridgeCall.Action, lease: AppleBridgeReply? = nil, value: CJ? = nil,
              capabilities: AppleCapabilities? = nil) async throws -> AppleBridgeReply {
        try await AppleBroker.shared.receive(.init(action,workspace:workspace,session:session,capabilities:capabilities,
            ticket:lease?.ticket,lease:lease?.lease,result:value.map(AppleResult.init(value:))),from:target,in:service.store)
    }

    func claim() async throws -> AppleBridgeReply {
        for _ in 0..<150 {
            let offer = try await send(.poll)
            if offer.ticket != nil {
                let lease = try await send(.claim,lease:offer)
                try await send(.check,lease:lease)
                return lease
            }
            try await Task.sleep(for:.milliseconds(20))
        }
        throw AppleFailure.timeout
    }
}

struct FileCopyAppleTests {
    @Test func crossDeviceSaveAndUnknownWrite() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await FileSaveFixture.make(root,grants:["read","list","transfer"])
        let peer = try await CopyPeer.attach(to:f)
        let sample = Data(repeating:0xff,count:FileCopyPlan.maximumBytes)
        try sample.write(to:f.folder.appending(path:"a.txt"),options:.atomic)
        let listing = try await f.service.fileLocation(.init(workspace:peer.workspace,area:f.page.area),device:f.second)
        let target = try #require(listing.locations.first { $0.provider == .apple }?.reference)
        let source = try #require(listing.locations.first { $0.provider == .host }?.reference)
        let rows = try await f.service.fileLocation(.init(workspace:peer.workspace,area:f.page.area,reference:source,
                                                        action:.browse),device:f.second)
        let item = try #require(rows.items.first { $0.name == "a.txt" })
        for attempt in 0...2 {
            let name = "Result-\(attempt).txt"
            let plan = FileCopyPlan(source:source,item:item.id,target:target,name:name)
            let prepare = Task { try await f.service.fileCopy(.prepare(plan),device:f.second) }
            defer { prepare.cancel() }
            let preview = try await peer.claim()
            #expect(preview.invocation?.operation == "details" && preview.invocation?.approver == nil)
            #expect(preview.invocation?.input == .object(["id":.string(""),"version":.string("")]))
            try await peer.send(.complete,lease:preview,value:.object(["kind":.string("folder"),"version":.string("v1")]))
            let pending = try await prepare.value
            let id = try #require(pending.id)
            #expect(pending.review?.target.device == peer.target)
            #expect(try await peer.send(.poll).ticket == nil)
            let inspected = try await f.service.fileCopy(.status(workspace:peer.workspace,id:id),device:f.first)
            let approval = try #require(inspected.review?.approval)
            let vote = FileCopyRequest.approve(workspace:peer.workspace,id:id,approval:approval)
            _ = try await f.service.fileCopy(vote,device:f.first)
            let dispatched = try await peer.claim()
            let write = try #require(dispatched.invocation)
            #expect(write.operation == "create" && write.approver == f.first && write.origin == f.second)
            #expect(write.target == peer.target && write.input["version"] == .string("v1"))
            #expect(write.input["bytes"] == .string(sample.base64EncodedString()))
            let digest = try #require(write.input["digest"])
            if attempt == 2 {
                try await peer.send(.disconnect)
            } else {
                let result = CJ.object(["kind":.string("file"),"version":.string("v2"),"name":.string(name),
                    "size":.int(sample.count),"digest":attempt == 0 ? digest : .string("incorrect")])
                try await peer.send(.complete,lease:dispatched,value:result)
            }
            #expect(try await f.copyStatus(id).status == (attempt == 0 ? .verified : .unknown))
            await #expect(throws:(any Error).self) { try await f.service.fileCopy(vote,device:f.first) }
            #expect(try Data(contentsOf:f.folder.appending(path:"a.txt")) == sample)
        }
    }

    @Test func readIntoSeparateHostGrantAndCancelDuringRead() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await FileSaveFixture.make(root)
        let peer = try await CopyPeer.attach(to:f)
        let list = try await f.service.fileLocation(.init(workspace:peer.workspace,area:f.page.area),device:f.second)
        let source = try #require(list.locations.first { $0.provider == .apple }?.reference)
        let target = try #require(list.locations.first { $0.provider == .host }?.reference)
        let browse = Task {
            try await f.service.fileLocation(.init(workspace:peer.workspace,area:f.page.area,reference:source,
                                                  action:.browse),device:f.second)
        }
        let request = try await peer.claim()
        let item = CJ.object(["id":.string("ticket"),"version":.string("v1"),"name":.string("blob.bin"),
                              "size":.int(3),"kind":.string("file"),"status":.string("local")])
        try await peer.send(.complete,lease:request,value:.object(["status":.string("ok"),"items":.array([item])]))
        let token = try #require(try await browse.value.items.first?.id)
        for cancelled in [true,false] {
            let plan = FileCopyPlan(source:source,item:token,target:target,name:"blob.bin")
            let result = try await f.service.fileCopy(.prepare(plan),device:f.second)
            let id = try #require(result.id), approval = try #require(result.review?.approval)
            _ = try await f.service.fileCopy(.approve(workspace:peer.workspace,id:id,approval:approval),device:f.second)
            let read = try await peer.claim()
            #expect(read.invocation?.operation == "read" && read.invocation?.approver == f.second)
            #expect(read.invocation?.input["id"] == .string("ticket"))
            let file = f.output.appending(path:plan.name)
            if cancelled {
                _ = try await f.service.fileCopy(.cancel(workspace:peer.workspace,id:id),device:f.second)
                await #expect(throws:(any Error).self) { try await peer.send(.check,lease:read) }
                #expect(try await f.copyStatus(id).status == .cancelled)
                #expect(!FileManager.default.fileExists(atPath:file.path))
            } else {
                let bytes = Data([0,17,255])
                let value = CJ.object(["bytes":.string(bytes.base64EncodedString()),"size":.int(3),
                    "digest":.string(ComponentAdapterHost.digest(bytes)),"version":.string("v1")])
                try await peer.send(.complete,lease:read,value:value)
                #expect(try await f.copyStatus(id).status == .verified)
                #expect(try Data(contentsOf:file) == bytes)
            }
        }
        try await peer.send(.disconnect)
    }
}
#endif
