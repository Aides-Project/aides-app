#if DEBUG
import Foundation
import AidesCore
import Testing
@testable import AidesServer

struct FileLocationAppleTests {
    @Test func onlyTheBoundDesktopGetsTheRequest() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let host = try Host(environment:["AIDES_DATA_DIR":root.path])
        let service = try await AidesService(host:host)
        let registry = ComponentRegistry(workspace:root)
        let origin = PairedDevice(name:"Twin"), target = PairedDevice(name:"Twin")
        let area = Area(name:"Test",icon:.book,sortOrder:0)
        let manifest = #"""
        {"schemaVersion":1,"minAidesVersion":"0.8.1","id":"testfiles","name":"Demo","version":"1.0.0",
         "connectors":[{"id":"source","name":"Source","entry":"connector/source.json"}],
         "views":[{"id":"panel","name":"Panel","entry":"views/panel.json","requires":["connector:source"]}]}
        """#
        let connector = #"""
        {"resources":[{"id":"apple","type":"resource"}],"operations":[
          {"id":"browse","name":"Browse","resources":["apple"],"availability":["view"],
           "execution":{"adapter":"host","capability":"apple","version":1,"profile":{"id":"apple.files"},"action":"read"},
           "effects":["read"],"input":{"type":"object","additionalProperties":false,"properties":{
            "folder":{"type":"string"},"query":{"type":"string"},"offset":{"type":"integer"},"limit":{"type":"integer"}}},
           "output":{"type":"object","additionalProperties":true}}]}
        """#
        let page = #"""
        {"title":"Panel","dataSources":[{"id":"rows","operation":"browse"}],"layout":[{"type":"text","text":"Files"}]}
        """#
        let package = LocalImport(source:"test",files:["component.json":Data(manifest.utf8),
            "connector/source.json":Data(connector.utf8),"views/panel.json":Data(page.utf8)])
        let workspace = try await service.store.update { state in
            state.app.devices += [origin,target]
            state.app.areas.append(area)
            var board = DeviceBoard()
            board.host = origin.id
            board.profiles = [origin,target].map { device in
                var profile = DeviceProfile(device.id,alias:device.name,enabled:false)
                profile.verifiedHost = device.id == origin.id
                return profile
            }
            state.devices = board
            try registry.install(package,state:&state)
            let id = try #require(state.installed?.keys.first)
            try state.bind(.init(area:area.id,component:id,kind:.connector,entry:"source"))
            let binding = try #require(state.bindings?.last)
            let actions = CJ.array([.string("browse")])
            state.components.settings[binding.id] = .object([
                "resources":.array([.string("apple")]),"operations":actions,
                "apple":.object(["profile":.string("apple.files"),"device":.id(target.id),"grant":.id(UUID()),
                    "resource":.string("opaque-root"),"revision":.int(binding.version),"cloud":.bool(false),
                    "label":.string("Selected folder"),"actions":actions])])
            try state.saveBinding(.object(["installation":.string(id),"area":.id(area.id),"kind":.string("view"),
                "entry":.string("panel"),"connector":.id(binding.id)]),registry:registry)
            return try #require(state.workspaceID)
        }
        let session = UUID()
        func bridge(_ action:AppleBridgeCall.Action, _ ticket:AppleBridgeReply? = nil,
                    mode:AppleSession? = nil, result:AppleResult? = nil) async throws -> AppleBridgeReply {
            let caps = mode.map { AppleCapabilities(os:"test",version:"0.8.1",session:$0,services:[
                .init(profile:"apple.files",access:.limited,operations:["browse","create"])]) }
            return try await AppleBroker.shared.receive(.init(action,workspace:workspace,session:session,
                capabilities:caps,ticket:ticket?.ticket,lease:ticket?.lease,result:result),from:target.id,in:service.store)
        }
        let context = FileLocationRequest(workspace:workspace,area:area.id)
        let offline = try await service.fileLocation(context,device:origin.id)
        #expect(offline.locations.first?.status == .offline)
        _ = try await bridge(.register,mode:.locked)
        #expect(try await service.fileLocation(context,device:origin.id).locations.first?.status == .locked)
        _ = try await bridge(.poll,mode:.interactive)
        let available = try await service.fileLocation(context,device:origin.id)
        let location = try #require(available.locations.first)
        #expect(location.device == target.id && location.actions == [.browse])
        let browse = FileLocationRequest(workspace:workspace,area:area.id,reference:location.reference,action:.browse)
        let task = Task { try await service.fileLocation(browse,device:origin.id) }
        defer { task.cancel() }
        var pending: AppleBridgeReply?
        for _ in 0..<150 {
            let poll = try await bridge(.poll)
            if poll.ticket != nil { pending = poll; break }
            try await Task.sleep(for:.milliseconds(20))
        }
        guard let pending else {
            _ = try await task.value
            Issue.record("The file request did not reach its registered desktop.")
            return
        }
        let lease = try await bridge(.claim,pending)
        let call = try #require(lease.invocation)
        #expect(call.origin == origin.id && call.target == target.id && call.resource == "opaque-root")
        #expect(call.operation == "browse" && call.input["folder"] == .string("") && !call.mutation)
        _ = try await bridge(.check,lease)
        let item = CJ.object(["id":.string("desktop-ticket"),"kind":.string("file"),"name":.string("Report.txt"),
                              "version":.string("v1"),"status":.string("cloudOnly"),"issue":.string("download")])
        let output = CJ.object(["status":.string("ok"),"items":.array([item]),"offset":.int(1),"more":.bool(false)])
        _ = try await bridge(.complete,lease,result:.init(value:output))
        let listing = try await task.value
        let row = try #require(listing.items.first)
        #expect(row.name == "Report.txt" && row.actions.isEmpty && row.issue == "download")
        #expect(row.id != "desktop-ticket")
        let changes: [(AppleAccess?,FileLocationStatus)] = [
            (.denied,.denied), (.notDetermined,.denied), (.writeOnly,.denied), (.restricted,.denied),
            (.unknown,.unavailable), (.limited,.unavailable), (nil,.unavailable)
        ]
        for (access, expected) in changes {
            let services: [AppleServiceStatus] = access.map {
                [.init(profile:"apple.files",access:$0,operations:$0 == .limited ? ["create"] : ["browse"])]
            } ?? []
            let caps = AppleCapabilities(os:"test",version:"0.8.1",
                                         session:.interactive,services:services)
            _ = try await AppleBroker.shared.receive(.init(.poll,workspace:workspace,session:session,
                capabilities:caps),from:target.id,in:service.store)
            let list = try await service.fileLocation(context,device:origin.id)
            let restricted = try #require(list.locations.first)
            #expect(restricted.device == target.id && restricted.status == expected)
            #expect(restricted.actions.isEmpty)
            await #expect(throws:ComponentAdapterError.denied) {
                try await service.resolveFileLocation(location.reference,item:row.id,device:origin.id)
            }
        }
        _ = try await bridge(.disconnect)
        let old = AppleCapabilities(os:"test",version:"0.8.0",session:.interactive,services:[])
        await #expect(throws:(any Error).self) {
            try await AppleBroker.shared.receive(.init(.register,workspace:workspace,session:UUID(),
                capabilities:old),from:target.id,in:service.store)
        }
        #expect(try await service.fileLocation(context,device:origin.id).locations.first?.status == .offline)
        await #expect(throws:(any Error).self) {
            try await service.resolveFileLocation(location.reference,item:row.id,device:origin.id)
        }
    }
}
#endif
