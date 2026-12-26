import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct HealthTileAccessTests {
    @Test func onlyTheMatchingAuthorizedViewCanSupplyASingleExplicitMetric() async throws {
        let area = UUID(), workspace = UUID()
        let item: ComponentJSON = .object([
            "id":.string("installed"),"generation":.string("generation"),
            "manifest":.object(["id":.string("health"),"widgets":.array([
                .object(["id":.string("googlehealth"),"requires":.array([.string("connector:googlehealth")])])])]),
            "connectors":.object(["googlehealth":.object([
                "operations":.array([.object(["id":.string("weight")]),.object(["id":.string("googlesleep")])]),
                "purposeUses":.object(["weight":.array([.string("display")]),"googlesleep":.array([.string("display")])])
            ])])])
        func binding(_ kind: String) -> ComponentJSON {
            .object(["id":.string(kind),"entry":.string("googlehealth"),"kind":.string(kind),"enabled":.bool(true),
                     "area":.string(area.uuidString),"installation":.string("installed"),"version":.number(3)])
        }
        let connector = binding("connector").updating("connection",.string("account"))
            .updating("resources",.array([.string("sleep"),.string("weight")]))
            .updating("operations",.array([.string("weight"),.string("googlesleep")]))
            .updating("resourcePurposes",.object(["weight":.array([.string("display")])]))
        let card = binding("widget").updating("connector",.string("connector")).updating("connectorVersion",.number(3))
        let view = binding("view").updating("connector",.string("connector")).updating("connectorVersion",.number(3))
        let account: ComponentJSON = .object(["id":.string("account"),"entry":.string("googlehealth"),
            "installation":.string("installed"),"serviceOperations":.array([.string("googlesleep"),.string("weight")])])
        var catalog = ComponentJSON.null
        var requests = [ComponentClient.Payload]()
        let client = ComponentClient(area:area) { body in
            if body["action"] == .string("catalog") { return catalog }
            requests.append(body)
            return .object(["expires":.number(floor(Date.now.timeIntervalSince1970) + 60)])
        }
        func choices(_ rows: [ComponentJSON], accountRow: ComponentJSON) async -> [HealthReviewChoice] {
            catalog = .object(["revision":.number(2),"widgetRevision":.number(9),"workspaceID":.string(workspace.uuidString),
                "installations":.array([item]),"connections":.array([accountRow]),"bindings":.array(rows)])
            await client.refresh(force:true)
            return client.healthTileChoices(card,item:item)
        }
        let ready = await choices([card,view,connector],accountRow:account)
        #expect(ready.map(\.metric) == ["weight"])
        #expect(requests.isEmpty)
        let choice = try #require(ready.first)
        _ = try await choice.week(client,item:item,widget:card)
        #expect(requests.count == 1)
        let request = try #require(requests.first)
        #expect(request["action"] == .string("healthReview"))
        #expect(request["days"] == .number(7) && request["compare"] == .bool(false))
        #expect(request["widget"] == .object(["binding":.string("widget"),"version":.number(3),"widgetRevision":.number(9)]))
        #expect(request["sources"] == .array([choice.selection]))
        #expect(request["metric"] == .string("weight") && request["heartRate"] == nil)
        for rows in [[card,connector], [card,view,connector,view.updating("id",.string("duplicate"))],
                     [card,view.updating("connector",.string("other")),connector],
                     [card,view,connector.updating("version",.number(4))],
                     [card,view,connector.updating("resourcePurposes",.object([:]))],
                     [card.updating("widgetLayout",.object(["hidden":.bool(true)])),view,connector]] {
            #expect(await choices(rows,accountRow:account).isEmpty)
        }
        let incomplete = account.updating("serviceOperations",nil)
        #expect(await choices([card,view,connector],accountRow:incomplete).isEmpty)
        let revoked = account.updating("serviceOperations",.array([.string("googlesleep")]))
        #expect(await choices([card,view,connector],accountRow:revoked).isEmpty)
        #expect(requests.count == 1)
    }
}
