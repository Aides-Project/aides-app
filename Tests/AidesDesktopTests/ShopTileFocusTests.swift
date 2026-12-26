import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ShopTileFocusTests {
    typealias J = ComponentJSON

    @MainActor final class Host {
        let workspace = UUID(), area = UUID(), device = UUID()
        let shop = "demo.myshopify.com"
        var account = UUID().uuidString
        var online = true, active = true, visible = true, allowed = true, hidden = false
        var target = "source"
        var connection = 1
        var operation = "low"
        var actions = [String]()
        var changed: (() async -> Void)?
        let focus = ShopTileFocus()
        let session = ServiceWidgetSession()

        var settings: J { .object(["resource":.string(shop),"location":.string("10"),"threshold":.number(-1)]) }
        var widget: J { binding("widget").updating("configuration",settings) }
        var view: J { binding("view").updating("connector",.string(target)) }

        func binding(_ kind: String) -> J {
            .object(["id":.string(kind),"kind":.string(kind),"installation":.string("one"),"entry":.string("shopify"),
                     "area":.string(area.uuidString),"version":.number(1),"connector":.string("source"),
                     "connectorVersion":.number(2),"enabled":.bool(true)])
        }

        var catalog: J {
            let low = J.array([.string("low")])
            let display = J.array([.string("display")])
            let profile = J.object(["adapter":.string("host"),"version":.number(1),"capability":.string("service"),
                                    "action":.string("read"),"profile":.object(["id":.string("shopify")])])
            let op = J.object(["id":.string("low"),"connection":.string("shopify"),"resources":.array([.string("shop")]),
                               "execution":profile,"availability":.array([.string("widget"),.string("view")]),
                               "effects":.array([.string("read"),.string("outbound")])])
            let definition = J.object(["operations":.array([op]),"purposeUses":.object(["low":display])])
            let source = J.object(["id":.string("source"),"kind":.string("connector"),"entry":.string("shopify"),
                "area":.string(area.uuidString),"installation":.string("one"),"version":.number(2),
                "enabled":.bool(true),"operations":low,"resources":.array([.string(shop)]),
                "connection":.string(account),"resourcePurposes":.object([shop:allowed ? display : .array([])])])
            let row = J.object(["id":.string(account),"entry":.string("shopify"),"installation":.string("one"),
                                "method":.string("oauth"),"declaration":.string("shopify"),"origin":.string("https://shopify.invalid"),
                                "name":.string("Demo"),"serviceOperations":low])
            let entry = J.object(["id":.string("shopify"),"requires":.array([.string("connector:shopify")])])
            let manifest = J.object(["id":.string("shopify"),"widgets":.array([entry]),"views":.array([entry])])
            let package = J.object(["id":.string("one"),"generation":.string("g"),"manifest":manifest,
                                    "connectors":.object(["shopify":definition])])
            let card = widget.updating("widgetLayout",.object(["hidden":.bool(hidden)]))
            return .object(["revision":.number(1),"workspaceID":.string(workspace.uuidString),
                "installations":.array([package]),"bindings":.array([source,card,view]),"connections":.array([row]),
                "accountAccess":.object([account:.object(["status":.string("active")])])])
        }

        func layout(tile: Bool) -> J {
            var input = J.object(["resource":.string("$state.resource"),"location":.string("$state.location"),
                                  "threshold":.string("$state.threshold")])
            if !tile { input = input.updating("page",.string("$state.page")) }
            let action = J.object(["id":.string("low"),"operation":.string(operation),"input":input])
            let text = J.object(["type":.string("text"),"text":.string("Stock")])
            let result = J.object(["type":.string("result"),"action":.string("low"),"itemsKey":.string("items"),
                                   "fields":.array([.string("title")])])
            var page = J.object(["title":.string("Stock"),"layout":.array([tile ? text : result])])
            if tile { return page.updating("dataSources",.array([action])).updating("target",.string("shopify")) }
            page = page.updating("actions",.array([action])).updating("presentationVersion",.number(4))
            return page.updating("state",.object(["resource":.string(""),"location":.string(""),"threshold":.string("5"),
                                                  "page":.string("1"),"item":.string(""),"days":.string("60")]))
        }

        lazy var client = ComponentClient(area:area) { [unowned self] fields in
            try await self.handle(fields)
        }

        func handle(_ fields: ComponentClient.Payload) async throws -> J {
            if fields["action"] == .string("catalog") { return self.catalog }
            self.actions.append(fields["action"]?.stringValue ?? "")
            guard fields["binding"] == self.widget["id"] else { throw ServerError.invalidResponse }
            if fields["action"] == .string("page") { return .object(["page":self.layout(tile:true)]) }
            guard fields["action"] == .string("invoke"), fields["readOnly"] == .bool(true),
                  fields["operation"] == .string("low"), fields["source"] == .string("low"),
                  fields["input"] == self.settings else { throw ServerError.invalidResponse }
            if let changed = self.changed { await changed() }
            return .object(["status":.string("ok"),"data":.object(["items":.array([])])])
        }

        var access: ShopTileAccess? {
            ShopTileAccess(client,widget:widget,device:device,connection:connection,
                           online:online,active:active,visible:visible)
        }

        func read() async {
            await client.refresh(force:true)
            guard let access else { return }
            await session.load(client,binding:widget,validate:access.filter.validate,scope:{ self.access?.lease })
        }

        func stage() async throws -> Bool {
            await client.refresh(force:true)
            let grant = try #require(access)
            return focus.stage(widget,access:grant,client:client)
        }
    }

    @Test func explicitReadOneShotReturnDoesNotReadView() async throws {
        let host = Host()
        await host.read()
        #expect(host.actions == ["page","invoke"] && host.session.snapshot != nil)
        let page = try ComponentPage(host.layout(tile:false),tables:["en":.object(["view.stock":.string("Stock")])])
        var form = ComponentActionForm()
        let state = try #require(page.content["state"])
        form.fields = state
        try #require(await host.stage())
        let route = try #require(host.focus.take(host.view))
        #expect(route.prefill(&form,view:host.view,page:page,client:host.client,device:host.device,
                              connection:host.connection,online:true))
        #expect(form.fields == state.updating("resource",.string(host.shop)).updating("location",.string("10"))
            .updating("threshold",.string("-1")))
        #expect(form.result == nil && form.actionID == nil && host.focus.take(host.view) == nil)
        #expect(host.actions == ["page","invoke"])
    }

    @Test(arguments:["account","permission","hidden","target","reconnect","device","offline","edited"])
    func cannotRestoreAfterGrantChangesOrOverwriteEdits(_ change: String) async throws {
        let host = Host()
        try #require(await host.stage())
        let view = host.view, page = try ComponentPage(host.layout(tile:false),tables:["en":.object(["view.stock":.string("Stock")])])
        var form = ComponentActionForm()
        form.fields = try #require(page.content["state"])
        switch change {
        case "account": host.account = UUID().uuidString
        case "permission": host.allowed = false
        case "hidden": host.hidden = true
        case "target": host.target = "another"
        case "reconnect": host.connection += 1
        case "offline": host.online = false
        case "edited": form.fields = form.fields.updating("item",.string("33"))
        default: break
        }
        await host.client.refresh(force:true)
        let route = try #require(host.focus.take(view))
        #expect(!route.prefill(&form,view:view,page:page,client:host.client,device:change == "device" ? UUID() : host.device,
                               connection:host.connection,online:host.online))
        #expect(form.fields.text("resource").isEmpty && host.actions.isEmpty)
    }

    @Test(arguments:["account","permission","background","hidden","offline","scrolled","expired"])
    func lateReadPurged(_ change: String) async throws {
        let host = Host()
        host.changed = { [unowned host] in
            switch change {
            case "account": host.account = UUID().uuidString
            case "permission": host.allowed = false
            case "background": host.active = false
            case "hidden": host.hidden = true
            case "offline": host.online = false
            case "scrolled": host.visible = false
            default: if let expiry = host.session.deadline { host.session.expire(at:expiry) }
            }
            await host.client.refresh(force:true)
        }
        await host.read()
        #expect(host.actions == ["page","invoke"])
        #expect(host.session.snapshot == nil && !host.session.current(host.access?.lease))
    }

    @Test func ordersOrDisabledDisplayCannotTriggerProviderRead() async throws {
        let host = Host()
        host.operation = "orders"
        await host.read()
        #expect(host.actions == ["page"] && host.session.snapshot == nil)
        host.allowed = false
        await host.read()
        #expect(host.actions == ["page"])
    }
}
