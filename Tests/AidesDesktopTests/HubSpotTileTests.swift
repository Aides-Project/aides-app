import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct HubSpotTileTests {
    typealias J = ComponentJSON

    @MainActor final class Host {
        let workspace = UUID(), area = UUID()
        var device = UUID(), account = UUID().uuidString
        var areaEnabled = true, active = true, online = true, visible = true, allowed = true, hidden = false, denied = false
        var connection = 1, target = "source", portal = "123", generation = "g", viewVersion = 1
        var operation = "due", status = "partial"
        var requests = [String]()
        var changed: (() async -> Void)?
        var manifest, definition, tile, tables: J?
        let session = HubSpotTileSession()
        let focus = HubSpotTileFocus()

        var fields: J { .object(["resource":.string(portal)]) }
        var widget: J { binding("widget").updating("configuration",fields) }
        var view: J { binding("view").updating("connector",.string(target)).updating("version",.number(Double(viewVersion))) }

        func binding(_ kind: String) -> J {
            .object(["id":.string(kind),"kind":.string(kind),"installation":.string("installed"),"entry":.string("hubspot"),
                     "area":.string(area.uuidString),"version":.number(1),"connector":.string("source"),
                     "connectorVersion":.number(2),"enabled":.bool(true)])
        }

        var catalog: J {
            let due = J.array([.string("due")])
            let display = J.array([.string("display")])
            let profile = J.object(["adapter":.string("host"),"version":.number(1),"capability":.string("service"),
                                    "action":.string("read"),"profile":.object(["id":.string("hubspot")])])
            let op = J.object(["id":.string("due"),"connection":.string("hubspot"),"resources":.array([.string("portal")]),
                               "execution":profile,"availability":.array([.string("widget"),.string("view")]),
                               "effects":.array([.string("read"),.string("outbound")])])
            let connector = (definition ?? J.object(["operations":.array([op])]))
                .updating("purposeUses",.object(["due":display]))
            let source = J.object(["id":.string("source"),"kind":.string("connector"),"entry":.string("hubspot"),
                "area":.string(area.uuidString),"installation":.string("installed"),"version":.number(2),
                "enabled":.bool(true),"operations":due,"resources":.array([.string(portal)]),
                "connection":.string(account),"resourcePurposes":.object([portal:allowed ? display : .array([])])])
            let row = J.object(["id":.string(account),"entry":.string("hubspot"),"installation":.string("installed"),
                                "method":.string("oauth"),"declaration":.string("hubspot"),"origin":.string("https://mcp.hubspot.com"),
                                "name":.string("Demo"),"serviceOperations":due])
            let entry = J.object(["id":.string("hubspot"),"requires":.array([.string("connector:hubspot")])])
            let base = J.object(["id":.string("hubspot"),"widgets":.array([entry]),"views":.array([entry])])
            let item = J.object(["id":.string("installed"),"generation":.string(generation),"manifest":manifest ?? base,
                                 "connectors":.object(["hubspot":connector])]).updating("locales",tables ?? .object(["en":.object(["tile.due":.string("Tasks due")])]))
            let card = widget.updating("widgetLayout",.object(["hidden":.bool(hidden)]))
            return .object(["areaEnabled":.bool(areaEnabled),"revision":.number(1),"workspaceID":.string(workspace.uuidString),
                "installations":.array([item]),"bindings":.array([source,card,view]),"connections":.array([row]),
                "accountAccess":.object([account:.object(["status":.string("active")])])])
        }

        var layout: J {
            let input = J.object(["resource":.string("$state.resource")])
            let action = J.object(["id":.string("due"),"operation":.string(operation),"input":input])
            let text = J.object(["type":.string("text"),"text":.string("Tasks due")])
            return .object(["presentationVersion":.number(4),"title":.string("Due"),"layout":.array([text]),
                            "dataSources":.array([action]),"target":.string("hubspot")])
        }

        lazy var client = ComponentClient(area:area) { [unowned self] fields in
            try await self.handle(fields)
        }

        func handle(_ fields: ComponentClient.Payload) async throws -> J {
            if fields["action"] == .string("catalog") { return catalog }
            requests.append(fields["action"]?.stringValue ?? "")
            guard fields["binding"] == widget["id"] else { throw ServerError.invalidResponse }
            if fields["action"] == .string("page") { return .object(["page":tile ?? layout]) }
            guard fields["action"] == .string("invoke"), fields["readOnly"] == .bool(true),
                  fields["operation"] == .string("due"), fields["source"] == .string("due"),
                  fields["input"] == self.fields else { throw ServerError.invalidResponse }
            let data = HubSpotTileReceiptTests.payload(status,count:status == "login" ? nil : 3,stamp:.now)
            if let changed { await changed() }
            if denied { return .object(["status":.string("denied")]) }
            return .object(["status":.string("ok"),"data":data])
        }

        var access: HubSpotTileAccess? {
            HubSpotTileAccess(client,widget:widget,device:device,connection:connection,
                              online:online,active:active,visible:visible)
        }

        func read() async {
            await client.refresh(force:true)
            await session.load(client,widget:widget,access:{ self.access })
        }
    }

    @Test func foregroundCountExpiresWithoutRefreshingAndLoginHasNoNumber() async throws {
        let host = Host()
        await host.read()
        let access = try #require(host.access)
        let receipt = try #require(host.session.current(access))
        #expect(receipt.value == .count(3,partial:true))
        #expect(host.session.current(access,now:receipt.asOf.addingTimeInterval(60)) == nil)
        host.session.expire(at:receipt.deadline)
        #expect(host.session.current(access) == nil)
        #expect(host.requests == ["page","invoke"])
        host.status = "login"
        await host.read()
        #expect(host.session.current(host.access)?.value == .login)
        host.denied = true
        await host.read()
        #expect(host.session.current(host.access) == nil && host.session.failure != nil)
        #expect(host.requests == ["page","invoke","page","invoke","page","invoke"])
    }

    @Test(arguments:["portal","account","hidden","denied","target","area","background","offline","scroll","device",
                     "reconnect","replaced","version","cancel"])
    func lateResponsesCannotRestoreCounts(_ change: String) async throws {
        let host = Host()
        host.changed = { [unowned host] in
            switch change {
            case "portal": host.portal = "456"
            case "account": host.account = UUID().uuidString
            case "hidden": host.hidden = true
            case "denied": host.allowed = false
            case "target": host.target = "other"
            case "background": host.active = false
            case "offline": host.online = false
            case "scroll": host.visible = false
            case "device": host.device = UUID()
            case "reconnect": host.connection += 1
            case "replaced": host.generation = "new"
            case "version": host.viewVersion += 1
            case "area": host.areaEnabled = false
            default: host.session.clear()
            }
            await host.client.refresh(force:true)
        }
        await host.read()
        #expect(host.requests == ["page","invoke"])
        #expect(host.session.current(host.access) == nil && host.session.deadline == nil)
    }

    @Test func rejectsRefreshForeignOperationsAndDisabledSourceBeforeInvocation() async {
        let host = Host()
        host.operation = "tasks"
        await host.read()
        host.operation = "due"
        host.tile = host.layout.updating("refresh",.number(60))
        await host.read()
        host.allowed = false
        await host.read()
        #expect(host.requests == ["page","page"])
        #expect(host.session.current(host.access) == nil)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_HUBSPOT_WIDGET"] != nil))
    func packageAndOneShotNavigation() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_TEST_HUBSPOT_WIDGET"])
        let unpacked = try UnpackedComponentFixture(at: URL(filePath: path))
        func json(_ name: String) throws -> J {
            try JSONDecoder().decode(J.self,from:Data(contentsOf:URL(filePath:path).appending(path:name + ".json")))
        }
        let tables = try ["en":json("locales/en"),"zh-Hans":json("locales/zh-Hans")]
        for code in ["en","zh-Hans"] {
            let host = Host()
            host.manifest = unpacked.manifest
            host.definition = try unpacked.connector("hubspot")
            host.tile = try unpacked.liveWidget("hubspot")
            host.tables = .object(tables)
            host.client.componentPreferences = [code]
            await host.read()
            let grant = try #require(host.access)
            #expect(host.session.current(grant)?.value == .count(3,partial:true))
            let page = try ComponentPage(json("views/hubspot"),tables:tables,preferences:[code])
            let state = try #require(page.content["state"])
            let view = host.view
            func prefill(_ route: HubSpotTileAccess, edited: Bool = false) -> Bool {
                var form = ComponentActionForm()
                form.fields = edited ? state.updating("owner",.string("987")) : state
                let result = route.prefill(&form,view:view,page:page,client:host.client,device:host.device,
                                           connection:host.connection,online:host.online)
                if result { #expect(form.fields == state.updating("resource",.string("123"))) }
                #expect(form.actionID == nil && form.result == nil)
                return result
            }
            try #require(host.focus.stage(grant,client:host.client,widget:host.widget))
            let route = try #require(host.focus.take(view))
            #expect(prefill(route))
            #expect(host.focus.take(view) == nil)
            #expect(!prefill(route,edited:true))
            host.connection += 1
            #expect(!prefill(route))
            host.connection -= 1
            host.allowed = false
            await host.client.refresh(force:true)
            #expect(!prefill(route))
            #expect(host.session.current(host.access) == nil)
            #expect(host.requests == ["page","invoke"])
        }
    }
}
