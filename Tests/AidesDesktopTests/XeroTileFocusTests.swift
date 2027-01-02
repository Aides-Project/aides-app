import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct XeroTileFocusTests {
    typealias J = ComponentJSON

    @MainActor final class Host {
        let area = UUID(), workspace = UUID()
        var account = UUID().uuidString, device = UUID(), connection = 1
        var tenant = UUID().uuidString.lowercased()
        var allowed = true, hidden = false, online = true, visible = true, active = true
        var target = "link", version = 1, generation = "first", profile = "xero", status = "active"
        var calls = [String]()
        var response = XeroTileWeekTests.zero
        var duringRead: (() async -> Void)?
        var operations = ["invoices","week"]
        var tables = ["en":J.object([:])]
        var component: J?, connector: J?, tile: J?, page: J?
        let session = ServiceWidgetSession()
        let focus = XeroTileFocus()

        func binding(_ kind: String) -> J {
            .object(["id":.string(kind),"kind":.string(kind),"entry":.string("xero"),
                     "area":.string(area.uuidString),"installation":.string("install"),
                     "enabled":.bool(true),"connector":.string("link"),"connectorVersion":.number(2),
                     "version":.number(Double(version))])
        }
        var widget: J { binding("widget").updating("configuration",.object(["resource":.string(tenant)])) }
        var view: J { binding("view").updating("connector",.string(target)) }

        var catalog: J {
            let display = J.array([.string("display")])
            let names = J.array(operations.map(J.string))
            let execution = J.object(["adapter":.string("host"),"version":.number(1),"capability":.string("service"),
                                      "action":.string("read"),"profile":.object(["id":.string(profile)])])
            let ops = operations.map { name in
                J.object(["id":.string(name),"connection":.string("xero"),"execution":execution,
                          "resources":.array([.string("tenant")]),"effects":.array([.string("read"),.string("outbound")]),
                          "availability":.array(name == "week" ? [.string("view"),.string("widget")] : [.string("view")])])
            }
            let definition = (connector ?? .object(["operations":.array(ops)]))
                .updating("purposeUses",.object(["week":display,"invoices":display]))
            let link = binding("connector").updating("connector",nil).updating("connectorVersion",nil)
                .updating("id",.string("link")).updating("version",.number(2)).updating("operations",names)
                .updating("connection",.string(account)).updating("resources",.array([.string(tenant)]))
                .updating("resourcePurposes",.object([tenant:allowed ? display : .array([])]))
            let row = J.object(["id":.string(account),"entry":.string("xero"),"installation":.string("install"),
                                "method":.string("oauth"),"declaration":.string("xero"),"origin":.string("https://api.xero.com"),
                                "name":.string("Demo"),"serviceOperations":names])
            let entry = J.object(["id":.string("xero"),"requires":.array([.string("connector:xero")])])
            let manifest = component ?? J.object(["id":.string("xero"),"widgets":.array([entry]),"views":.array([entry])])
            let package = J.object(["id":.string("install"),"generation":.string(generation),"manifest":manifest,
                                    "connectors":.object(["xero":definition]),"locales":.object(tables)])
            let card = widget.updating("widgetLayout",.object(["hidden":.bool(hidden)]))
            return .object(["workspaceID":.string(workspace.uuidString),"revision":.number(1),
                "installations":.array([package]),"bindings":.array([link,card,view]),"connections":.array([row]),
                "accountAccess":.object([account:.object(["status":.string(status)])])])
        }

        func layout(widget: Bool) -> J {
            let base = J.object(["title":.string("Xero"),"presentationVersion":.number(4)])
            func action(_ name: String) -> J {
                let keys = XeroNativeAccess.inputs[name] ?? []
                let input = J.object(Dictionary(uniqueKeysWithValues:keys.map { ($0,J.string("$state." + $0)) }))
                return .object(["id":.string(name),"operation":.string(name),"input":input])
            }
            if widget {
                let text = J.object(["type":.string("text"),"text":.string("Week")])
                return tile ?? base.updating("target",.string("xero")).updating("layout",.array([text]))
                    .updating("dataSources",.array([action("week")]))
            }
            let names = ["organisations","invoices","invoice","payables","week","profit"]
            let results = names.map { name in
                J.object(["type":.string("result"),"action":.string(name),
                          "itemsKey":.string("items"),"fields":.array([.string("number")])])
            }
            let state = J.object(["resource":.string(""),"id":.string(""),"side":.string("payable"),
                                  "page":.string("1"),"basis":.string("accrual"),"from":.string(""),"to":.string("")])
            return page ?? base.updating("state",state).updating("actions",.array(names.map(action))).updating("layout",.array(results))
        }

        lazy var client = ComponentClient(area:area) { [unowned self] fields in
            try await self.handle(fields)
        }

        func handle(_ fields: ComponentClient.Payload) async throws -> J {
            let action = fields["action"]?.stringValue ?? ""
            if action == "catalog" { return catalog }
            calls.append(action)
            guard fields["binding"] == widget["id"] else { throw ServerError.invalidResponse }
            if action == "page" { return .object(["page":layout(widget:true)]) }
            guard action == "invoke", fields["readOnly"] == .bool(true), fields["source"] == .string("week"),
                  fields["operation"] == .string("week"), fields["input"] == widget["configuration"]
            else { throw ServerError.invalidResponse }
            await duringRead?()
            return .object(["status":.string("ok"),"data":response])
        }

        var access: XeroTileAccess? {
            XeroTileAccess(client,widget:widget,device:device,connection:connection,online:online,active:active,visible:visible)
        }

        func read() async {
            await client.refresh(force:true)
            await session.load(client,binding:widget,validate:XeroTileWeek.validate,scope:{ self.access?.lease })
        }

        func stage() -> Bool {
            guard let access else { return false }
            return focus.stage(widget,session:session,access:access,client:client)
        }

        func consume(_ form: inout ComponentActionForm) throws -> Bool {
            let loaded = try ComponentPage(layout(widget:false),tables:tables,preferences:client.componentPreferences)
            return focus.take(view)?.prefill(&form,view:view,page:loaded,client:client,device:device,
                                              connection:connection,online:online) == true
        }
    }

    @Test(arguments:[false,true]) func manualWeekReopensOnlyMatchingFilter(_ partial: Bool) async throws {
        let h = Host()
        await h.client.refresh(force:true)
        #expect(XeroTileFocus.applies(h.widget,client:h.client))
        #expect(!XeroTileFocus.applies(h.view,client:h.client))
        #expect(!h.stage() && h.calls.isEmpty)
        if partial { h.response = h.response.updating("status",.string("partial")).updating("count",nil).updating("items",.array([])) }
        await h.read()
        let week = try #require(h.access?.week(in:h.session))
        #expect(week.count == (partial ? nil : 0))
        try #require(h.stage())
        h.focus.keepOnly(.component(h.view.fieldID))
        var form = ComponentActionForm()
        try #require(try h.consume(&form))
        #expect(form.fields == h.layout(widget:false)["state"]?.updating("resource",.string(h.tenant))
            .updating("from",.string(week.from)).updating("to",.string(week.to)).updating("side",.string("payable")))
        #expect(form.result == nil && form.actionID == nil)
        #expect(h.focus.take(h.view) == nil)
        #expect(h.calls == ["page","invoke"])
    }

    @Test(arguments:["account","tenant","target","version","generation","device","offline","reconnect","revoked",
                     "hidden","purpose","operation","profile","draft","receipt","automatic","away"])
    func staleRouteOrExistingWorkNeverReplaced(_ change: String) async throws {
        let h = Host()
        await h.read()
        try #require(h.stage())
        var form = ComponentActionForm()
        switch change {
        case "account": h.account = UUID().uuidString
        case "tenant": h.tenant = UUID().uuidString.lowercased()
        case "target": h.target = "other"
        case "version": h.version += 1
        case "generation": h.generation = "next"
        case "device": h.device = UUID()
        case "offline": h.online = false
        case "reconnect": h.connection += 1
        case "revoked": h.status = "paused"
        case "hidden": h.hidden = true
        case "purpose": h.allowed = false
        case "operation": h.operations = ["week"]
        case "profile": h.profile = "jira"
        case "draft": form.fields = .object(["id":.string("unsaved")])
        case "receipt": form.result = .object(["status":.string("ok")])
        case "automatic": h.page = h.layout(widget:false).updating("dataSources",h.layout(widget:true)["dataSources"])
        default: h.focus.keepOnly(.dashboard)
        }
        await h.client.refresh(force:true)
        let before = form.fields, result = form.result
        #expect(try !h.consume(&form))
        #expect(form.fields == before && form.result == result)
        #expect(h.focus.take(h.view) == nil)
        #expect(h.calls == ["page","invoke"])
    }

    @Test func staleRepliesAndMaliciousLayoutsCannotStage() async throws {
        let h = Host()
        h.duringRead = { [unowned h] in h.connection += 1 }
        await h.read()
        #expect(h.session.snapshot == nil && !h.stage())
        h.duringRead = nil
        h.tile = h.layout(widget:true).updating("target",.string("wrong"))
        await h.read()
        #expect(h.session.snapshot == nil && !h.stage())
        h.tile = nil
        h.visible = false
        await h.read()
        h.visible = true
        h.active = false
        await h.read()
        #expect(h.calls == ["page","invoke","page"])
    }
}
