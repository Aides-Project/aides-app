import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct MiroSessionTests {
    @MainActor private final class Host {
        let area = UUID(), device = UUID()
        let first = "miro.1.A=", second = "miro.1.B="
        let workspace = UUID().uuidString
        let version = String(repeating:"b",count:64)
        let fields = ["board":["resource"],"create":["resource","boardVersion","kind","shape","frame","text","x","y"]]
        var connected = true
        var requests = [ComponentJSON]()
        var enabled = true
        var approval: ComponentJSON?
        var writing = false
        var reject = false
        var page: ComponentJSON {
            let actions: [ComponentJSON] = fields.map { name, keys in
                let input = Dictionary(uniqueKeysWithValues: keys.map { ($0,ComponentJSON.string("$state."+$0)) })
                return .object(["id":.string(name),"operation":.string(name),"input":.object(input)])
            }
            return .object(["title":.string("Miro"),"actions":.array(actions),
                            "layout":.array([.object(["type":.string("text"),"text":.string("Miro")])])])
        }
        var binding: ComponentJSON {
            .object(["id":.string("v"),"entry":.string("miro"),"kind":.string("view"),"area":.string(area.uuidString),
                     "enabled":.bool(true),"version":.number(1),"installation":.string("app"),
                     "connector":.string("source"),"connectorVersion":.number(3)])
        }
        var widget: ComponentJSON {
            binding.updating("id",.string("w")).updating("kind",.string("widget"))
                .updating("configuration",.object(["resource":.string(second),"frame":.string("canvas")]))
        }
        var catalog: ComponentJSON {
            let ops: [ComponentJSON] = fields.keys.sorted().map { op in
                .object(["id":.string(op),"availability":.array([.string("view")]),"connection":.string("miro"),
                         "execution":.object(["adapter":.string("host"),"version":.number(1),
                              "capability":.string("service"),"profile":.object(["id":.string("miro")]),
                              "action":.string(op == "board" ? "read":"create")])])
            }
            let purposes = Dictionary(uniqueKeysWithValues: fields.keys.map { ($0,ComponentJSON.array([.string("display")])) })
            let connector = ComponentJSON.object(["operations":.array(ops),"purposeUses":.object(purposes)])
            let package = ComponentJSON.object(["id":.string("app"),"manifest":.object(["id":.string("miro")]),
                "generation":.string("1"),"connectors":.object(["miro":connector])])
            let names = ComponentJSON.array(fields.keys.sorted().map(ComponentJSON.string))
            let source = ComponentJSON.object(["id":.string("source"),"kind":.string("connector"),
                "installation":.string("app"),"entry":.string("miro"),"area":.string(area.uuidString),
                "enabled":.bool(enabled),"connection":.string("account"),"version":.number(3),
                "operations":names,"resources":.array([.string(first),.string(second)])])
            let account = ComponentJSON.object(["id":.string("account"),"entry":.string("miro"),
                "installation":.string("app"),"serviceOperations":names])
            return .object(["workspaceID":.string(workspace),"revision":.number(enabled ? 1:2),
                "installations":.array([package]),"bindings":.array([binding,widget,source]),"connections":.array([account]),
                "accountAccess":.object(["account":.object(["status":.string("active")])])])
        }
        lazy var client = ComponentClient(area:area) { [unowned self] fields in
            if fields["action"] == .string("catalog") { return self.catalog }
            let request = ComponentJSON.object(fields)
            self.requests.append(request)
            if request.text("action") == "invoke" {
                self.writing = request.text("operation") == "create"
                self.approval = request["requestID"]
                return .object(["status":.string("waiting"),"pickup":.bool(true),
                    "approval":self.approval ?? .null,"summary":.string("Review")])
            }
            guard request.text("action") == "approve", request["approval"] == self.approval else {
                throw ServerError.invalidResponse
            }
            if self.reject { throw ServerError.response(status:403,message:"Private") }
            if request["allow"] == .bool(false) { return .object(["status":.string("denied")]) }
            let rows: [ComponentJSON] = self.writing ? [.object(["id":.string("1"),"title":.string("private")])] : []
            return .object(["status":.string("ok"),"data":.object(["status":.string("ok"),
                "team":.string("1"),"board":.string("B="),"resource":.string(self.second),
                "boardVersion":.string(self.version),"items":.array(rows)])])
        }

        func start() async throws -> MiroSession {
            await client.refresh(force:true)
            let focus = MiroWidgetFocus()
            focus.stage(widget,target:"v",client:client,device:device)
            let location = focus.consume(binding,client:client,device:device)
            #expect(location == widget["configuration"])
            #expect(focus.consume(binding,client:client,device:device) == nil)
            let content = try ComponentPage(page)
            return try #require(MiroSession(client:client,binding:binding,page:content,location:location,
                                            connected:{ self.connected },makeLinks:{ _,_,_ in nil }))
        }
    }

    private func settle(_ session: MiroSession) async throws {
        let deadline = ContinuousClock.now.advanced(by:.seconds(2))
        while session.busy, ContinuousClock.now < deadline { await Task.yield() }
        try #require(!session.busy)
    }

    @Test func widgetAndPairedApprovalOnlyUseCurrentLocation() async throws {
        let host = Host()
        let session = try await host.start()
        #expect(session.resource == host.second && session.frame == "canvas")
        #expect(host.requests.isEmpty)
        session.read()
        session.read()
        try await settle(session)
        let pending = try #require(session.pending)
        await session.pickup(pending,interval:.zero)
        try await settle(session)
        let board = try #require(session.board)
        #expect(host.requests.count == 2 && host.requests.last?.flag("pickup") == true)
        session.stage(board.create(frame:"canvas",center:.zero,shape:"square",text:"private"))
        #expect(host.requests.count == 2)
        session.submit()
        session.submit()
        try await settle(session)
        let write = try #require(session.pending)
        session.decide(write,allow:true)
        session.decide(write,allow:true)
        try await settle(session)
        session.submit()
        #expect(host.requests.count == 4)
        #expect(host.requests[2]["input"]?["boardVersion"] == .string(host.version))
        #expect(session.board == nil && session.preview == nil && session.pending == nil)
        #expect(session.receipts == [.object(["id":.string("1"),"state":.string("create")])])
        session.choose(resource:host.first)
        #expect(session.frame.isEmpty && session.receipts.isEmpty)
    }

    @Test(arguments:["denial","revoke","disconnect","device","stale"])
    func invalidate(_ failure: String) async throws {
        let host = Host()
        let session = try await host.start()
        let focus = MiroWidgetFocus()
        focus.stage(host.widget,target:"v",client:host.client,device:host.device)
        session.read()
        try await settle(session)
        let pending = try #require(session.pending)
        switch failure {
        case "denial": session.decide(pending,allow:false)
        case "revoke":
            host.reject = true
            await session.pickup(pending,interval:.zero)
        case "disconnect": host.connected = false
        case "device":
            #expect(focus.consume(host.binding,client:host.client,device:UUID()) == nil)
            #expect(focus.consume(host.binding,client:host.client,device:host.device) == nil)
            session.close()
        default:
            host.enabled = false
            await host.client.refresh(force:true)
            #expect(focus.consume(host.binding,client:host.client,device:host.device) == nil)
        }
        try await settle(session)
        session.decide(pending,allow:true)
        #expect(!host.requests.contains { $0.flag("allow") })
        #expect(session.board == nil)
        if failure != "denial" { #expect(!session.current) }
    }
}
