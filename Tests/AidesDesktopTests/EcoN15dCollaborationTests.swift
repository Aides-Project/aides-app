import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct EcoN15dCollaborationTests {
    @Test func reviewedDiscoveryOnly() async throws {
        typealias JSON = ComponentJSON
        let area = UUID()
        let installation = JSON.string(UUID().uuidString)
        let page = JSON.object(["id":.string("panel"),"kind":.string("view"),"area":.string(area.uuidString),
            "installation":installation,"entry":.string("itinerary"),"enabled":.bool(true),
            "version":.number(1),"connector":.string("plans"),"connectorVersion":.number(2)])
        let connector = JSON.object(["id":.string("plans"), "kind":.string("connector"),"entry":.string("itinerary"),
            "version":.number(2),"area":.string(area.uuidString),"installation":installation,
            "enabled":.bool(true),"operations":.array([.string("trips"),.string("items")]),
            "selectionRestricted":.bool(true)])
        let item = JSON.object(["id":installation, "source":.string("local"),
            "manifest":.object(["id":.string("travel")]),"generation":.string(UUID().uuidString),
            "memberAreas":.array([.string(area.uuidString)])])
        for fault in ["none","unofficial","missing","revoked","stale","misbound","expired","project"] {
            let installed = fault == "unofficial" ? item.updating("source",.string("github")) : item
            var source = connector
            switch fault {
            case "missing": source = source.updating("operations",.array([.string("items")]))
            case "misbound": source = source.updating("entry",.string("aeroapi"))
            case "expired": source = source.updating("expires",.number(1))
            case "revoked": source = source.updating("enabled",.bool(false))
            case "stale": source = source.updating("version",.number(3))
            case "project": source = source.updating("projects",.array([.string(UUID().uuidString)]))
            default: break
            }
            let catalog = JSON.object(["revision":.number(1),"memberships":.bool(true),"areaEnabled":.bool(true),
                "selectionHandoffs":.bool(true),"workspaceID":.string(UUID().uuidString),
                "bindings":.array([page,source]),"installations":.array([installed])])
            let client = ComponentClient(area:area) { body in
                #expect(body["action"] == .string("catalog"))
                return catalog
            }
            await client.refresh()
            #if DEBUG
            #expect(client.collaborationSource(page,component:"travel",entry:"itinerary") == (fault == "none"))
            #else
            #expect(!client.collaborationSource(page,component:"travel",entry:"itinerary"))
            #endif
            #expect(!client.selectionMayRetain(from:page))
            #expect(!client.collaborationSource(page,component:"email",entry:"gmail"))
            client.invalidate()
            #expect(!client.collaborationSource(page,component:"travel",entry:"itinerary"))
        }
    }
}
