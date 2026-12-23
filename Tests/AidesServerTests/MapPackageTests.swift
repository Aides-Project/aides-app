import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct MapPackageTests {
    private func package(minimum: String = "0.8.1", profile: String = "apple.maps",
                         layout: String = #"{"type":"map","title":"@l10n:map.title"}"#) throws -> PackageContract {
        let manifest = #"""
        {"schemaVersion":1,"minAidesVersion":"\#(minimum)","id":"demo","name":"Demo","version":"1.0.0",
         "connectors":[{"id":"source","name":"Source","entry":"connector/source.json"}],
         "views":[{"id":"places","name":"Places","entry":"views/places.json","requires":["connector:source"]}]}
        """#
        let connector = #"""
        {"resources":[{"id":"apple","type":"resource"}],"operations":[{
          "id":"search","name":"Find","resources":["apple"],"availability":["view","agent"],
          "execution":{"adapter":"host","capability":"apple","version":1,"profile":{"id":"\#(profile)"},"action":"read"},
          "effects":\#(profile == "apple.maps" ? #"["read","outbound"]"# : #"["read"]"#),
          "input":{"type":"object","additionalProperties":false,"properties":{"query":{"type":"string"}},"required":["query"]},
          "output":{"type":"object"}}]}
        """#
        let view = #"""
        {"presentationVersion":4,"title":"@l10n:map.title","layout":[\#(layout)],"state":{"query":""},
         "actions":[{"id":"search","operation":"search","input":{"query":"$state.query"}}]}
        """#
        return PackageContract(files: ["component.json": Data(manifest.utf8),
            "connector/source.json": Data(connector.utf8), "views/places.json": Data(view.utf8),
            "locales/en.json": Data(#"{"map.title":"Places"}"#.utf8)])
    }

    @Test func surfaceAndServiceRequireEachOther() throws {
        let (manifest, definitions) = try package().validate()
        let item = InstalledComponent(manifest: manifest, source: "test", hashes: [:], definitions: definitions)
        #expect(item.hostRequirements == .object(["apple":.int(1)]))
        #expect(throws: StorageError.self) { try package(minimum: "0.8.0").validate() }
        #expect(throws: StorageError.self) { try package(profile: "apple.contacts").validate() }
        #expect(throws: StorageError.self) {
            try package(layout: #"{"type":"button","action":"search","title":"@l10n:map.title"}"#).validate()
        }
    }

    @Test func manualApprovalAndDeviceWarning() throws {
        for operation in MapControl.fields.keys {
            let route = try #require(AppleRoute.resolve(profile: MapControl.profile, operation: operation))
            let op = CJ.object(["effects":.array(route.effects.map(CJ.string))])
            #expect(ComponentInvocation.needsApproval(op, payload: .object(["readOnly":.bool(false)])))
            #expect(AppleHost.impact(route, input: .object([:]))?.contains("selected Mac") == true)
        }
    }
}

#if DEBUG
extension MapPackageTests {
    @Test func cardIsTemporaryPrivateAndRevocable() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let host = try Host(environment:["AIDES_DATA_DIR":root.path])
        let service = try await AidesService(host:host)
        var state = await service.store.snapshot()
        let sender = PairedDevice(name:"Twin"), target = PairedDevice(name:"Twin"), reviewer = PairedDevice(name:"Other")
        state.app.devices += [sender,target,reviewer]
        var board = DeviceBoard()
        board.host = target.id
        board.profiles = [sender,target,reviewer].map { device in
            var profile = DeviceProfile(device.id,alias:device.name,enabled:false)
            profile.verifiedHost = device.id == target.id
            return profile
        }
        state.devices = board
        let area = Area(name:"Map",icon:.book,sortOrder:0)
        state.app.areas.append(area)
        let registry = ComponentRegistry(workspace:host.directory)
        try registry.install(LocalImport(source:"test",files:try package().files),state:&state)
        let key = try #require(state.installed?.keys.first)
        try state.bind(ComponentBinding(area:area.id,component:key,kind:.connector,entry:"source"))
        let binding = try #require(state.bindings?.last)
        let actions: CJ = .array([.string("search")])
        state.components.settings[binding.id] = .object([
            "operations":actions,"resources":.array([.string("apple")]),
            "apple":.object(["profile":.string(MapControl.profile),"actions":actions,"device":.id(target.id),
                "grant":.id(UUID()),"resource":.string("opaque"),"label":.string("Maps"),
                "revision":.int(binding.version),"cloud":.bool(false)])])
        let message = Message("Find",role:.user)
        var chat = Chat(title:"Test",role:.area,areaID:area.id)
        chat.messages = [message]
        state.app.chats.append(chat)
        let run = Run(chatID:chat.id,input:message,modelID:nil)
        state.runs.append(run)
        let id = UUID()
        var row: [String:CJ] = ["apple":.bool(true),"source":.string("agent"),"task":.id(run.id),
            "status":.string("ok"),"operation":.string("search"),"device":.id(sender.id),
            "executionDevice":.id(target.id),"approver":.id(reviewer.id),"binding":.id(binding.id),
            "generation":.id(try #require(binding.generation)), "version":.int(binding.version),
            "digest":.string("test"),"hostGrant":.string("test"),"evidence":AppleReview.mapReceipt]
        let projection = CJ.object(["items":.array([.object(["name":.string("Synthetic place"),
            "point":MapPoint(latitude:10,longitude:20)!.json,"address":.string("")])])])
        try state.retainAppleReview(&row,id:id,map:projection)
        state.components.receipts[id] = .object(row)
        #expect(!String(decoding:try JSONEncoder().encode(state.components.receipts),as:UTF8.self).contains("Synthetic place"))
        #expect(state.agentReceipts(run.id).first?.1["evidence"] == AppleReview.mapReceipt)
        #expect(state.agentReceipts(run.id).first?.1["map"] == nil)
        #expect(state.mapCard(task:run.id,device:sender.id) == nil)
        state.transitionRun(at:state.runs.count - 1,to:.completed)
        #expect(state.mapCard(task:run.id,device:sender.id)?["data"] == projection)
        #expect(state.mapCard(task:run.id,device:reviewer.id) == nil)
        #expect(state.mapCard(task:run.id,device:target.id) == nil)
        var changed = state
        changed.app.chats[changed.app.chats.count - 1].messages.append(Message("Next",role:.user))
        #expect(changed.mapCard(task:run.id,device:sender.id) == nil)
        changed = state
        changed.components.settings[binding.id] = nil
        #expect(changed.mapCard(task:run.id,device:sender.id) == nil)
        state.pruneAppleReviews(expiring:id)
        #expect(state.mapCard(task:run.id,device:sender.id) == nil)
    }
}
#endif
