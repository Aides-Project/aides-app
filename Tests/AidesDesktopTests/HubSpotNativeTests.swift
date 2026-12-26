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
