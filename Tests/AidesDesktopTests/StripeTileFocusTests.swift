import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct StripeTileFocusTests {
    typealias J = ComponentJSON

    @MainActor final class Host {
        let area = UUID(), workspace = UUID()
        var account = UUID().uuidString, device = UUID(), connection = 1
        var resource = "acct_Test42", viewResource: String?
        var allowed = true, hidden = false, online = true, visible = true, active = true
        var target = "link", version = 1, generation = "first", profile = "stripe", status = "active"
        var calls = [String]()
        var response = StripeTileReportTests.raw
        var denied = false
        var duringRead: (() async -> Void)?
        var operations = ["invoices","overdue"]
        var tables = ["en":J.object([:])]
        var component: J?, connector: J?, tile: J?, page: J?
        let session = ServiceWidgetSession()
        let focus = StripeTileFocus()

        func binding(_ kind: String) -> J {
            .object(["id":.string(kind),"kind":.string(kind),"entry":.string(kind == "widget" ? "overdue" : "stripe"),
                     "area":.string(area.uuidString),"installation":.string("install"),
                     "enabled":.bool(true),"connector":.string("link"),"connectorVersion":.number(2),
                     "version":.number(Double(version))])
        }
        var widget: J { binding("widget").updating("configuration",.object(["resource":.string(resource)])) }
        var view: J { binding("view").updating("connector",.string(target))
            .updating("configuration",.object(["resource":.string(viewResource ?? resource)])) }

        var catalog: J {
            let display = J.array([.string("display")])
            let names = J.array(operations.map(J.string))
            let execution = J.object(["adapter":.string("host"),"version":.number(1),"capability":.string("service"),
                                      "action":.string("read"),"profile":.object(["id":.string(profile)])])
            let ops = operations.map { name in
                J.object(["id":.string(name),"connection":.string("stripe"),"execution":execution,
                          "resources":.array([.string("account")]),"effects":.array([.string("read"),.string("outbound")]),
                          "availability":.array(name == "overdue" ? [.string("view"),.string("widget")] : [.string("view")])])
            }
            let definition = (connector ?? .object(["operations":.array(ops)]))
                .updating("purposeUses",.object(["overdue":display,"invoices":display]))
            let link = binding("connector").updating("connector",nil).updating("connectorVersion",nil)
                .updating("id",.string("link")).updating("version",.number(2)).updating("operations",names)
                .updating("connection",.string(account)).updating("resources",.array([.string(resource)]))
                .updating("resourcePurposes",.object([resource:allowed ? display : .array([])]))
            let row = J.object(["id":.string(account),"entry":.string("stripe"),"installation":.string("install"),
                                "method":.string("token"),"declaration":.string("stripe"),"origin":.string("https://api.stripe.com"),
                                "name":.string("Demo"),"serviceOperations":names])
            let entry = J.object(["id":.string("stripe"),"requires":.array([.string("connector:stripe")])])
            let manifest = component ?? J.object(["id":.string("stripe"),"widgets":.array([entry.updating("id",.string("overdue"))]),"views":.array([entry])])
            let package = J.object(["id":.string("install"),"generation":.string(generation),"manifest":manifest,
                                    "connectors":.object(["stripe":definition]),"locales":.object(tables)])
            let card = widget.updating("widgetLayout",.object(["hidden":.bool(hidden)]))
            return .object(["workspaceID":.string(workspace.uuidString),"revision":.number(1),
                "installations":.array([package]),"bindings":.array([link,card,view]),"connections":.array([row]),
                "accountAccess":.object([account:.object(["status":.string(status)])])])
        }

        func layout(widget: Bool) -> J {
            let base = J.object(["title":.string("Stripe"),"presentationVersion":.number(4)])
            if widget {
                let text = J.object(["type":.string("text"),"text":.string("Check")])
                let source = J.object(["id":.string("overdue"),"operation":.string("overdue"),
                    "input":.object(["resource":.string("$state.resource")])])
                return tile ?? base.updating("target",.string("stripe")).updating("layout",.array([text]))
                    .updating("dataSources",.array([source]))
            }
            let keys = StripeNativeAccess.inputs["invoices"] ?? [:]
            let action = J.object(["id":.string("invoices"),"operation":.string("invoices"),
                                   "input":.object(keys.mapValues { .string("$state." + $0) })])
            let result = J.object(["type":.string("result"),"action":.string("invoices"),
                                   "itemsKey":.string("items"),"fields":.array([.string("remaining")])])
            let state = J.object(["resource":.string(""),"invoiceState":.string("overdue"),"currency":.string(""),
                                  "page":.string("1"),"from":.string(""),"to":.string("")])
            let resource = J.object(["format":.string("resource"),"type":.string("string")])
            let config = J.object(["type":.string("object"),"properties":.object(["resource":resource]),
                                   "required":.array([.string("resource")]),"additionalProperties":.bool(false)])
            return page ?? base.updating("state",state).updating("configuration",config)
                .updating("actions",.array([action])).updating("layout",.array([result]))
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
            guard action == "invoke", fields["readOnly"] == .bool(true), fields["source"] == .string("overdue"),
                  fields["operation"] == .string("overdue"), fields["input"] == widget["configuration"]
            else { throw ServerError.invalidResponse }
            await duringRead?()
            if denied { return .object(["status":.string("denied")]) }
            return .object(["status":.string("ok"),"data":response])
        }

        var access: StripeTileAccess? {
            StripeTileAccess(client,widget:widget,device:device,connection:connection,online:online,active:active,visible:visible)
        }

        func read() async {
            await client.refresh(force:true)
            await session.load(client,binding:widget,validate:StripeTileReport.validate,scope:{ self.access?.lease })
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

    @Test(arguments:["ok","partial","empty"]) func clickPreservesHostWindow(_ status: String) async throws {
        let h = Host()
        await h.client.refresh(force:true)
        #expect(StripeTileFocus.applies(h.widget,client:h.client))
        #expect(!StripeTileFocus.applies(h.view,client:h.client))
        #expect(!h.stage() && h.calls.isEmpty)
        if status != "ok" { h.response = h.response.updating("status",.string(status)).updating("items",.array([])) }
        await h.read()
        let report = try #require(h.access?.report(in:h.session))
        #expect(report.partial == (status == "partial"))
        try #require(h.stage())
        h.focus.keepOnly(.component(h.view.fieldID))
        h.session.clear()
        var form = ComponentActionForm()
        try #require(try h.consume(&form))
        #expect(form.fields == h.layout(widget:false)["state"]?.updating("resource",.string(h.resource))
            .updating("from",.string("2024-02-01")).updating("to",.string("2024-03-01")))
        #expect(form.result == nil && form.actionID == nil && h.focus.take(h.view) == nil)
        #expect(h.calls == ["page","invoke"])
    }

    @Test(arguments:["account","resource","viewResource","target","version","generation","device","offline",
                     "reconnect","revoked","hidden","purpose","invoices","overdue","profile","draft","receipt",
                     "automatic","away","filter"])
    func staleRouteOrExistingWorkNeverReplaced(_ change: String) async throws {
        let h = Host()
        await h.read()
        try #require(h.stage())
        var form = ComponentActionForm()
        switch change {
        case "account": h.account = UUID().uuidString
        case "resource": h.resource = "acct_Another"
        case "viewResource": h.viewResource = "acct_Another"
        case "target": h.target = "other"
        case "version": h.version += 1
        case "generation": h.generation = "next"
        case "device": h.device = UUID()
        case "offline": h.online = false
        case "reconnect": h.connection += 1
        case "revoked": h.status = "paused"
        case "hidden": h.hidden = true
        case "purpose": h.allowed = false
        case "invoices","overdue": h.operations.removeAll { $0 == change }
        case "profile": h.profile = "jira"
        case "draft": form.fields = .object(["invoice":.string("unsaved")])
        case "receipt": form.result = .object(["status":.string("ok")])
        case "automatic": h.page = h.layout(widget:false).updating("dataSources",h.layout(widget:true)["dataSources"])
        case "filter":
            let page = h.layout(widget:false)
            h.page = page.updating("state",page["state"]?.updating("currency",.string("JPY")))
        default: h.focus.keepOnly(.dashboard)
        }
        await h.client.refresh(force:true)
        let before = form.fields, result = form.result
        #expect(try !h.consume(&form))
        #expect(form.fields == before && form.result == result)
        #expect(h.focus.take(h.view) == nil)
        #expect(h.calls == ["page","invoke"])
    }

    @Test(arguments:["scope","account","expired","purpose","hidden","scrolled","background","offline","cancel"])
    func lateReplyCannotRestoreBalances(_ reason: String) async {
        let h = Host()
        h.duringRead = { [unowned h] in
            switch reason {
            case "scope": h.operations = ["invoices"]
            case "account": h.account = UUID().uuidString
            case "expired": if let deadline = h.session.deadline { h.session.expire(at:deadline) }
            case "purpose": h.allowed = false
            case "hidden": h.hidden = true
            case "scrolled": h.visible = false
            case "background": h.active = false
            case "offline": h.online = false
            default: h.session.clear()
            }
            await h.client.refresh(force:true)
        }
        await h.read()
        #expect(h.calls == ["page","invoke"])
        #expect(h.session.snapshot == nil && !h.stage())
    }

    @Test func noFallbackToDetailsOrWiderWindow() async throws {
        let h = Host()
        let tile = h.layout(widget:true)
        let source = try #require(tile.items("dataSources").first)
        let widened = source.updating("input",source["input"]?.updating("from",.string("2024-01-01")))
        for changed in [source.updating("operation",.string("invoices")),widened] {
            h.tile = tile.updating("dataSources",.array([changed]))
            await h.read()
            #expect(!h.stage() && h.session.snapshot == nil)
        }
        h.tile = nil
        h.operations = ["invoices"]
        await h.read()
        #expect(h.calls == ["page","page"])
        h.operations = ["overdue"]
        await h.read()
        #expect(h.access?.report(in:h.session) != nil && !h.stage())
        #expect(h.calls == ["page","page","page","invoke"])
    }

    @Test(arguments:["denied","forbidden","rateLimited","offline","unavailable","malformed"])
    func failedReloadForgetsEarlierReport(_ issue: String) async throws {
        let h = Host()
        await h.read()
        try #require(h.access?.report(in:h.session) != nil)
        h.denied = issue == "denied"
        h.response = h.response.updating("status",.string(issue)).updating("items",.array([]))
        await h.read()
        #expect(h.access?.report(in:h.session) == nil && !h.stage())
        if h.denied || issue == "forbidden" { #expect(h.session.snapshot == nil && h.session.failure != nil) }
        #expect(h.calls == ["page","invoke","page","invoke"])
    }
}
