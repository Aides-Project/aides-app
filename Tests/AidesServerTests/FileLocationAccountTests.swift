#if DEBUG
import Foundation
import AidesCore
import Testing
@testable import AidesServer

struct FileLocationAccountTests {
    @Test func sameLabelDifferentAuthorizedRootsAndEpochs() throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let registry = ComponentRegistry(workspace:root)
        var state = ServerState()
        let area = Area(name:"Test",icon:.book,sortOrder:0)
        let other = Area(name:"Other",icon:.book,sortOrder:1)
        let owner = PairedDevice(name:"Host"), remote = PairedDevice(name:"Remote")
        state.app.devices = [owner,remote]
        state.app.areas = [area,other]
        var host = DeviceProfile(owner.id,alias:"Fixture",enabled:true)
        host.verifiedHost = true
        state.devices = DeviceBoard()
        state.devices?.host = owner.id
        state.devices?.profiles = [host]
        let manifest = #"""
        {"id":"testdav","name":"DAV","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
         "connectors":[{"id":"dav","name":"Source","entry":"connector/dav.json"}],
         "views":[{"id":"panel","name":"Panel","entry":"views/panel.json","requires":["connector:dav"]}]}
        """#
        let connector = #"""
        {"connections":[{"id":"webdav","origin":"https://webdav.invalid"}],"resources":[{"id":"item"}],
         "operations":[{"id":"browse","name":"Browse","effects":["read","outbound"],"availability":["view"],
         "connection":"webdav","resources":["item"],"input":{"type":"object","additionalProperties":true},
         "output":{"type":"object","additionalProperties":true},
         "execution":{"adapter":"host","capability":"service","action":"read","version":1,"profile":{"id":"webdav"}}}]}
        """#
        let view = #"""
        {"title":"Panel","dataSources":[{"id":"list","operation":"browse"}],"layout":[{"type":"text","text":"DAV"}]}
        """#
        try registry.install(.init(source:"test",files:["component.json":Data(manifest.utf8),
            "connector/dav.json":Data(connector.utf8),"views/panel.json":Data(view.utf8)]),state:&state)
        let installation = try #require(state.installed?.values.first?.installation)
        let workspace = try #require(state.workspaceID)
        state.components.areaMembers = [area.id:[installation.uuidString],other.id:[installation.uuidString]]
        var clients = [UUID]()
        for index in 0...1 {
            let id = UUID()
            clients.append(id)
            let registration = CJ.object(["installation":.id(installation),"entry":.string("dav"),"name":.string("Same"),
                "declaration":.string("webdav"),"origin":.string(WebDAVService.origin),"method":.string("appPassword"),
                "subject":.string("sensitive"),"endpoint":.string("https://source.test/private-\(index)/Reports/"),
                "scopes":.array([.string("dav.list")]),"hostCapabilities":HostCapability.advertisement])
            let account = try HostAccount(registration:registration,id:id,generation:UUID(),owner:owner.id,state:state)
            state.components.connections[id] = try .encoding(account)
            state.reconcileAccounts()
            try state.saveBinding(.object(["installation":.id(installation),"area":.id(area.id),"kind":.string("connector"),
                "entry":.string("dav"),"resources":.array([.string("dav")]),"connection":.id(id),
                "operations":.array([.string("browse")])]),registry:registry)
            let source = try #require(state.bindings?.last)
            try state.saveBinding(.object(["installation":.id(installation),"area":.id(area.id),"kind":.string("view"),
                "entry":.string("panel"),"connector":.id(source.id)]),registry:registry)
        }
        func locations(_ inArea: Area) throws -> [ResolvedFileLocation] {
            try state.fileLocations(workspace:workspace,area:inArea.id,project:nil,device:remote.id,desktops:[])
        }
        let initial = try locations(area)
        try #require(initial.count == 2)
        #expect(try locations(other).isEmpty)
        #expect(Set(initial.map(\.location.id)).count == 2)
        #expect(initial.allSatisfy { $0.location.actions == [.browse] })
        #expect(Set(initial.map(\.location.account)).count == 2)
        #expect(Set(initial.map(\.location.root)).count == 2)
        #expect(initial.allSatisfy { !$0.location.root.contains(" · ") && $0.location.account?.contains(" · ") == false })
        let raw = String(decoding:try JSONEncoder().encode(initial.map(\.location)),as:UTF8.self)
        for fragment in ["sensitive","source.test","appPassword","private-","webdav.invalid"] {
            #expect(!raw.contains(fragment))
        }
        let first = try #require(initial.first { $0.settings["connection"] == .id(clients[0]) })
        try first.check(in:state,device:remote.id)
        let item = try ResolvedLocationItem(row:.object(["name":.string("Only-in-memory.txt"),
            "kind":.string("file"),"path":.string("Only-in-memory.txt"),"etag":.string(""),"code":.int(200)]),
            provider:.webdav, folder:"", allowed:[.browse])
        let issued = try state.context.fileLocationTickets.issue([item],reference:first.location.reference,device:remote.id)
        let token = try #require(issued.first?.id)
        let encoded = String(decoding:try state.workspaceSnapshot(),as:UTF8.self)
        #expect(!encoded.contains("Only-in-memory.txt") && !encoded.contains(token))
        var independent = state
        independent.clearConnectionTickets([clients[1]])
        #expect(!independent.context.fileLocationTickets.isEmpty)
        independent.clearConnectionTickets([clients[0]])
        #expect(independent.context.fileLocationTickets.isEmpty)
        #expect(!state.context.fileLocationTickets.isEmpty)
        state.accounts.links[clients[0]]?.paused = true
        #expect(throws:(any Error).self) { try first.check(in:state,device:remote.id) }
        let paused = try locations(area)
        #expect(paused.filter { $0.location.status == .paused && $0.location.actions.isEmpty }.count == 1)
        #expect(paused.filter { $0.location.status == .available }.count == 1)
        state.accounts.links[clients[0]]?.paused = false
        state.accounts.links[clients[0]]?.generation = UUID()
        #expect(throws:(any Error).self) { try first.check(in:state,device:remote.id) }
        state.accounts.links[clients[0]]?.status = .reauthorizationRequired
        #expect(try locations(area).filter { $0.location.status == .expired }.count == 1)
        state.accounts.links[clients[0]]?.status = .disconnected
        let remaining = try locations(area)
        #expect(remaining.count == 1)
        #expect(remaining.first?.location.root == "Reports")
        #expect(remaining.first?.location.account?.contains(String(clients[1].uuidString.prefix(8))) == false)
    }
}
#endif
