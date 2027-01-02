import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ProjectWidgetFocusTests {
    @MainActor final class Host {
        let area = UUID(), device = UUID(), workspace = UUID()
        let entry: String, list: String, resource: String
        var requests = [String]()
        var active = true, visible = true, granted = true, allowed = true
        var connection = "one", targetConnector = "link", profile: String
        var zone = "Asia/Shanghai"
        var bindingVersion = 1
        let focus = ProjectWidgetFocus()

        init(_ entry: String = "asana") {
            self.entry = entry
            self.profile = entry
            switch entry {
            case "jira": list = "issues"; resource = "jira.aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa.12"
            case "trello": list = "cards"; resource = "trello.000000000000000000000001.000000000000000000000002"
            default: list = "tasks"; resource = "asana.12.13"
            }
        }

        var view: ComponentJSON {
            .object(["id":.string("view"),"kind":.string("view"),"entry":.string(entry),
                "installation":.string("app"),"area":.string(area.uuidString),"version":.number(1),
                "enabled":.bool(true),"connector":.string(targetConnector),"connectorVersion":.number(1)])
        }
        var widget: ComponentJSON {
            view.updating("id",.string("widget")).updating("kind",.string("widget"))
                .updating("connector",.string("link")).updating("version",.number(Double(bindingVersion)))
                .updating("widgetLayout",.object(["hidden":.bool(!visible)]))
                .updating("configuration",.object(["resource":.string(resource),"zone":.string(zone)]))
        }
        var catalog: ComponentJSON {
            let op = ComponentJSON.object(["id":.string(list),"connection":.string(entry),
                "availability":.array([.string("view"),.string("widget")]),
                "execution":.object(["adapter":.string("host"),"version":.number(1),"capability":.string("service"),
                    "action":.string("read"),"profile":.object(["id":.string(profile)])])])
            let connector = ComponentJSON.object(["operations":.array([op]),
                "purposeUses":.object([list:.array([.string("display")])])])
            let package = ComponentJSON.object(["id":.string("app"),"generation":.string("original"),
                "manifest":.object(["id":.string("project-management")]),"connectors":.object([entry:connector])])
            let link = ComponentJSON.object(["id":.string("link"),"kind":.string("connector"),"entry":.string(entry),
                "installation":.string("app"),"area":.string(area.uuidString),"version":.number(1),
                "enabled":.bool(true),"connection":.string(connection),"operations":.array([.string(list)]),
                "resources":.array(granted ? [.string(resource)] : []),
                "dataPurposes":.array(allowed ? [.string("display")] : [])])
            let account = ComponentJSON.object(["id":.string(connection),"entry":.string(entry),
                "installation":.string("app"),"serviceOperations":.array([.string(list)])])
            return .object(["workspaceID":.string(workspace.uuidString),"revision":.number(1),
                "installations":.array([package]),"bindings":.array([link,view,widget]),"connections":.array([account]),
                "accountAccess":.object([connection:.object(["status":.string(active ? "active":"disconnected")])])])
        }
        lazy var client = ComponentClient(area:area) { [unowned self] fields in
            if fields["action"] == .string("catalog") { return self.catalog }
            self.requests.append(fields["action"]?.stringValue ?? "unknown")
            throw ServerError.invalidResponse
        }

        func page(tile: Bool, automatic: Bool = false) throws -> ComponentPage {
            let input: ComponentJSON = tile
                ? .object(["resource":.string("$state.resource"),"zone":.string("$state.zone"),"period":.string("upcoming")])
                : .object(["resource":.string("$state.resource"),"zone":.string("$state.zone"),
                           "period":.string("$state.period"),"page":.string("$state.page")])
            let action = ComponentJSON.object(["id":.string(list),"operation":.string(list),"input":input])
            let state = ComponentJSON.object(["resource":.string(""),"zone":.string("UTC"),"page":.string("1"),
                "period":.string("upcoming"),"selected":.bool(false),"id":.string(""),"message":.string("")])
            var content = ComponentJSON.object(["title":.string("Project"),
                "layout":.array([.object(["type":.string("text"),"text":.string("Project")])])])
            if tile || automatic { content = content.updating("dataSources",.array([action])) }
            if tile { content = content.updating("target",.string(entry)) }
            else { content = content.updating("state",state).updating("actions",.array([action])) }
            return try ComponentPage(content)
        }

        func stage() async throws -> Bool {
            await client.refresh(force:true)
            return focus.stage(widget,page:try page(tile:true),client:client,device:device)
        }

        func consume(_ page: ComponentPage, form: inout ComponentActionForm,
                     online: Bool = true, pairedDevice: UUID? = nil) -> Bool {
            focus.take(view)?.prefill(&form,view:view,page:page,client:client,
                                      device:pairedDevice ?? device,online:online) == true
        }
    }

    @Test(arguments:["asana","trello","jira"])
    func onlyPrefillUpcomingOnce(_ entry: String) async throws {
        let host = Host(entry)
        let page = try host.page(tile:false)
        var form = ComponentActionForm()
        form.fields = try #require(page.content["state"])
        try #require(await host.stage())
        #expect(host.consume(page,form:&form))
        #expect(form.fields == page.content["state"]?.updating("resource",.string(host.resource)).updating("zone",.string(host.zone)))
        #expect(host.focus.take(host.view) == nil)
        #expect(host.requests.isEmpty)
    }

    @Test(arguments:["account","revoked","hidden","narrowed","purpose","profile","version","device","offline"])
    func recheckLiveAccessEvenAtSameRevision(_ change: String) async throws {
        let host = Host()
        let page = try host.page(tile:false)
        var form = ComponentActionForm()
        form.fields = try #require(page.content["state"])
        try #require(await host.stage())
        switch change {
        case "account": host.connection = "two"
        case "revoked": host.active = false
        case "hidden": host.visible = false
        case "narrowed": host.granted = false
        case "purpose": host.allowed = false
        case "profile": host.profile = "jira"
        case "version": host.bindingVersion += 1
        default: break
        }
        await host.client.refresh(force:true)
        #expect(!host.consume(page,form:&form,online:change != "offline",pairedDevice:change == "device" ? UUID() : nil))
        #expect(form.fields == page.content["state"])
        #expect(host.requests.isEmpty)
    }

    @Test func staleAndCrossSourceTilesCannotStage() async throws {
        let host = Host("jira")
        let stale = host.widget
        host.targetConnector = "another"
        #expect(try await !host.stage())
        host.targetConnector = "link"
        host.zone = "not a timezone"
        #expect(try await !host.stage())
        host.zone = "UTC"
        host.bindingVersion += 1
        await host.client.refresh(force:true)
        let tile = try host.page(tile:true)
        #expect(!host.focus.stage(stale,page:tile,client:host.client,device:host.device))
        #expect(!host.focus.stage(host.widget,page:try Host("trello").page(tile:true),client:host.client,device:host.device))
        #expect(host.focus.take(host.view) == nil)
        #expect(host.requests.isEmpty)
    }

    @Test func preserveDraftAndRejectAutomaticLoading() async throws {
        let host = Host("trello")
        let page = try host.page(tile:false)
        var form = ComponentActionForm()
        let initial = try #require(page.content["state"])
        let draft = initial.updating("message",.string("unsaved")).updating("id",.string("selected"))
        form.fields = draft
        try #require(await host.stage())
        #expect(!host.consume(page,form:&form))
        #expect(form.fields == draft)
        form.fields = initial
        try #require(await host.stage())
        let automatic = try host.page(tile:false,automatic:true)
        #expect(!host.consume(automatic,form:&form))
        #expect(form.fields == initial)
        try #require(await host.stage())
        host.focus.keepOnly(.dashboard)
        #expect(host.focus.take(host.view) == nil)
        #expect(host.requests.isEmpty)
    }
}
