import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct GroupHubSpotNativeTests {
    typealias J = ComponentJSON
    @MainActor final class Host {
        let area = UUID(), workspace = UUID()
        var portal = "321"
        var account = UUID().uuidString
        var activities = true, active = true
        var calls = [String]()
        let keys = HubSpotNativeAccess.inputs.keys.sorted()

        var binding: J {
            .object(["id":.string("view"),"kind":.string("view"),"entry":.string("hubspot"),"enabled":.bool(true),
                     "installation":.string("app"),"area":.string(area.uuidString),"connector":.string("link"),
                     "version":.number(1),"connectorVersion":.number(1)])
        }

        var catalog: J {
            let ops = keys.map { name in
                J.object(["id":.string(name),"connection":.string("hubspot"),"resources":.array([.string("portal")]),
                          "availability":.array([.string("view")]),
                          "execution":.object(["adapter":.string("host"),"version":.number(1),"action":.string("read"),
                                               "capability":.string("service"),"profile":.object(["id":.string("hubspot")])])])
            }
            let uses = Dictionary(uniqueKeysWithValues:keys.map { ($0,J.array([.string("display")])) })
            let definition = J.object(["operations":.array(ops),"purposeUses":.object(uses)])
            let package = J.object(["id":.string("app"),"generation":.string("one"),
                                    "manifest":.object(["id":.string("hubspot")]),"connectors":.object(["hubspot":definition])])
            let grant = J.object(["id":.string("link"),"kind":.string("connector"),"entry":.string("hubspot"),
                                 "enabled":.bool(true),"installation":.string("app"),"area":.string(area.uuidString),
                                 "version":.number(1),"resources":.array([.string(portal)]),"connection":.string(account),
                                 "operations":.array(keys.map(J.string))])
            let permitted = keys.filter { activities || $0 != "activities" }
            let user = J.object(["id":.string(account),"entry":.string("hubspot"),"installation":.string("app"),
                                "method":.string("oauth"),"origin":.string("https://mcp.hubspot.com"),
                                "name":.string("Same display name"),"declaration":.string("hubspot"),
                                "serviceOperations":.array(permitted.map(J.string))])
            return .object(["workspaceID":.string(workspace.uuidString),"revision":.number(1),
                "installations":.array([package]),"bindings":.array([binding,grant]),"connections":.array([user]),
                "accountAccess":.object([account:.object(["status":.string(active ? "active":"disconnected")])])])
        }

        lazy var client = ComponentClient(area:area) { [unowned self] fields in
            if fields["action"] == .string("catalog") { return self.catalog }
            self.calls.append(fields["action"]?.stringValue ?? "")
            throw ServerError.invalidResponse
        }

        func page(automatic: Bool = false, portal: String = "") throws -> ComponentPage {
            let actions = keys.map { key in
                let refs = Dictionary(uniqueKeysWithValues:(HubSpotNativeAccess.inputs[key] ?? []).map { ($0,J.string("$state." + $0)) })
                return J.object(["id":.string(key),"operation":.string(key),"input":.object(refs)])
            }
            let nodes = keys.map { J.object(["type":.string("result"),"action":.string($0),"itemsKey":.string("items"),
                                            "fields":.array([.string("id")])]) }
            let keys = Set(HubSpotNativeAccess.inputs.values.flatMap { $0 })
            let fields = J.object(Dictionary(uniqueKeysWithValues:keys.map { name in
                (name, J.string(name == "page" ? "1" : name == "resource" ? portal : ""))
            }))
            var body = J.object(["presentationVersion":.number(4),"title":.string("HubSpot"),"actions":.array(actions),
                                 "layout":.array(nodes),"state":fields])
            if automatic {
                body = body.updating("dataSources",.array([.object(["id":.string("list"),"operation":.string("deals")])]))
            }
            return try ComponentPage(body,tables:["en":.object(["view.hubspot":.string("HubSpot")])])
        }
    }

    @Test func liveAccessDropsOldResultsWithoutAutomaticReads() async throws {
        let host = Host()
        await host.client.refresh(force:true)
        let page = try host.page()
        let lease = try #require(ComponentServiceDraft(host.client,binding:host.binding,page:page))
        let access = try #require(HubSpotNativeAccess(host.client,binding:host.binding,page:page))
        #expect(access.allowed == Set(host.keys) && access.portal == host.portal)
        #expect(lease.current(host.client,binding:host.binding,page:page,online:true))
        #expect(!lease.current(host.client,binding:host.binding,page:page,online:false))
        #expect(!lease.current(host.client,binding:host.binding,page:page,online:true,now:.now.addingTimeInterval(86401)))
        let preset = try host.page(portal:"42")
        let automatic = try host.page(automatic:true)
        #expect(!HubSpotNativeAccess.accepts(preset) && !HubSpotNativeAccess.accepts(automatic))
        host.activities = false
        await host.client.refresh(force:true)
        let limited = try #require(HubSpotNativeAccess(host.client,binding:host.binding,page:page))
        #expect(limited.allowed == access.allowed.subtracting(["activities"]))
        #expect(!lease.current(host.client,binding:host.binding,page:page,online:true))
        let refreshed = try #require(ComponentServiceDraft(host.client,binding:host.binding,page:page))
        host.account = UUID().uuidString
        await host.client.refresh(force:true)
        #expect(!refreshed.current(host.client,binding:host.binding,page:page,online:true))
        let switched = try #require(HubSpotNativeAccess(host.client,binding:host.binding,page:page))
        #expect(switched.accountLabel != limited.accountLabel)
        let other = try #require(ComponentServiceDraft(host.client,binding:host.binding,page:page))
        host.portal = "999"
        await host.client.refresh(force:true)
        #expect(!other.current(host.client,binding:host.binding,page:page,online:true))
        host.active = false
        await host.client.refresh(force:true)
        #expect(HubSpotNativeAccess(host.client,binding:host.binding,page:page) == nil)
        #expect(host.calls.isEmpty)
    }
}

extension GroupHubSpotNativeTests {
    var instant: Date { Date(timeIntervalSince1970:1_704_067_200) } // Monday, 2024-01-01 UTC
    var portal: String { "321" }

    func submit(_ query: HubSpotNativeRead?, _ rows: [J], _ extra: [String:J] = [:]) throws -> ComponentActionForm {
        let read = try #require(query)
        let page = try Host().page()
        let action = try #require(page.action(read.name))
        let prepared = try #require(read.prepare(action))
        #expect(read.prepare(action.updating("input",read.input)) == nil)
        var form = ComponentActionForm()
        form.fields = page.content["state"] ?? .null
        let input = try form.begin(prepared.action,row:prepared.row,data:[:],page:page)
        #expect(input == read.input && input["_selection"] == nil)
        if let number = input["page"] { #expect(number == .number(Double(read.page))) }
        var info = J.object(["source":.string("HubSpot"),"resource":.string(portal),"status":.string("ok"),
                             "page":.number(Double(read.page)),"asOf":.string(instant.ISO8601Format())])
        for (key,value) in extra { info = info.updating(key,value) }
        form.result = info.updating("summary",.array([info])).updating("items",.array(rows))
        return form
    }

    func selected(_ form: ComponentActionForm) throws -> HubSpotNativeSelection {
        try #require(HubSpotNativeSelection(form,portal:portal,now:instant))
    }

    func filters() throws -> HubSpotNativeSelection {
        let pipeline = J.object(["id":.string("sale-A"),"title":.string("Sales")])
        let choices = try selected(submit(.root("pipelines",portal:portal),[pipeline]))
        #expect(choices.stages("Sales") == nil)
        let stage = J.object(["id":.string("custom_stage"),"title":.string("Review"),"pipeline":.string("sale-A")])
        return try selected(submit(choices.stages("sale-A"),[stage]))
    }

    @Test func scopedChoicesAndDetails() throws {
        let stages = try filters()
        let query = stages.search("deals",pipeline:"sale-A",stage:"custom_stage",owner:"12")
        let deal = J.object(["id":.string("9007199254740993"),"title":.string("Deal"),"pipeline":.string("sale-A"),
                             "owner":.string("12"),"stage":.string("custom_stage"),"stageTitle":.string("Review")])
        let result = try submit(query,[deal])
        #expect(HubSpotNativeSelection(result,portal:"999",now:instant) == nil)
        let deals = try selected(result)
        #expect(deals.detail("contacts",deal:"9007199254740992") == nil)
        let contact = J.object(["id":.string("1"),"title":.string("Lee")])
        let contacts = try selected(submit(deals.detail("contacts",deal:deal.fieldID),
                                            [contact,contact.updating("id",.string("2"))]))
        #expect(contacts.rows.map(\.fieldID) == ["1","2"])
        #expect(contacts.detail("tasks",deal:"1") == nil)
        let activities = try selected(submit(contacts.detail("activities",deal:deal.fieldID),[],["status":.string("unknown")]))
        #expect(activities.read.input["page"] == nil)
        let task = J.object(["id":.string("5"),"state":.string("WAITING")])
        let tasks = try selected(submit(activities.detail("tasks",deal:deal.fieldID),[task]))
        #expect(tasks.read.input["deal"] == deal["id"])
        for invalid in [deal.updating("owner",.string("1")),deal.updating("pipeline",.string("B")),
                        deal.updating("stage",.string("other")),deal.updating("email",.string("hidden")),
                        deal.updating("url",.string("https://unexpected.invalid"))] {
            let mismatch = try submit(query,[invalid])
            #expect(HubSpotNativeSelection(mismatch,portal:portal,now:instant) == nil)
        }
    }

    @Test func partialWeekAndInclusiveDates() throws {
        let choices = try filters()
        #expect(choices.search("deals",pipeline:"sale-B") == nil)
        #expect(choices.search("deals",pipeline:"sale-A",stage:"Review") == nil)
        #expect(choices.search("deals",pipeline:"sale-A",owner:"012") == nil)
        #expect(choices.search("deals",pipeline:"sale-A",start:"2024-01-01",end:"2024-12-31") != nil)
        for end in ["","2023-12-31","2024-02-30","2025-01-01"] {
            #expect(choices.search("deals",pipeline:"sale-A",start:"2024-01-01",end:end) == nil)
        }
        let query = choices.search("followup",pipeline:"sale-A",owner:"12")
        var info: [String:J] = ["status":.string("partial"),"start":.string("2024-01-01"),
                                "end":.string("2024-01-07"),"next":.number(2)]
        let first = try selected(submit(query,[],info))
        #expect(first.turn(to:3) == nil && first.turn(to:0) == nil)
        let deal = J.object(["id":.string("2"),"pipeline":.string("sale-A"),"owner":.string("12"),
                             "close":.string("2024-01-07T23:59:59Z"),"stage":.string("custom_stage"),
                             "title":.string("Deal"),"stageTitle":.string("Review"),"followup":.string("unknown")])
        info["next"] = nil
        let second = try selected(submit(first.turn(to:2),[deal],info))
        #expect(second.turn(to:1) == query && second.turn(to:3) == nil)
        info["status"] = .string("ok")
        let misleading = try submit(query,[deal],info)
        #expect(HubSpotNativeSelection(misleading,portal:portal,now:instant) == nil)
    }

    @Test func totalsRequireFreshForegroundReceipt() throws {
        let read = HubSpotNativeRead.root("due",portal:portal)
        let count = J.object(["count":.number(0)])
        var form = try submit(read,[count])
        #expect(HubSpotNativeSelection(form,portal:portal,now:instant.addingTimeInterval(59.99)) != nil)
        for seconds in [-1,60,100] {
            #expect(HubSpotNativeSelection(form,portal:portal,now:instant.addingTimeInterval(Double(seconds))) == nil)
        }
        for extra in [["status":J.string("unknown")],["resource":.string("333")],["page":.number(2)],["next":.number(2)]] {
            let mismatch = try submit(read,[count],extra)
            #expect(HubSpotNativeSelection(mismatch,portal:portal,now:instant) == nil)
        }
        form.fields = form.fields.updating("resource",.string("333"))
        #expect(HubSpotNativeSelection(form,portal:portal,now:instant) == nil)
    }

    @Test func lateReceiptsCannotSurviveRebindingOrRevocation() async throws {
        let host = Host()
        await host.client.refresh(force:true)
        let page = try host.page()
        let read = HubSpotNativeRead.root("due",portal:portal)
        let form = try submit(read,[.object(["count":.number(11)])])
        let lease = try #require(ComponentServiceDraft(host.client,binding:host.binding,page:page,started:instant))
        func visible(_ online: Bool = true) -> Bool {
            HubSpotNativeSelection.current(form,client:host.client,binding:host.binding,page:page,lease:lease,
                                           online:online,now:instant.addingTimeInterval(5)) != nil
        }
        #expect(visible() && !visible(false))
        host.active = false
        await host.client.refresh(force:true)
        #expect(!visible())
        host.account = UUID().uuidString
        host.active = true
        await host.client.refresh(force:true)
        #expect(!visible())
        #expect(host.calls.isEmpty)
    }
}
