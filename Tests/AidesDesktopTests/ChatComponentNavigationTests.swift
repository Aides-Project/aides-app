import AidesCore
@testable import AidesDesktop
import Foundation
import Testing

@MainActor
struct ChatComponentNavigationTests {
    @Test func entryDoesNotLoadAPageOrGrantItToAnotherProject() async {
        let area = UUID(), project = UUID(), installation = UUID(), connector = UUID(), view = UUID()
        let member: ComponentJSON = .object([
            "id":.string(installation.uuidString),
            "manifest":.object(["views":.array([.object(["id":.string("pick"),"name":.string("Library")])])]),
            "pageNames":.object(["view.pick":.object(["chatEntry":.bool(true)])])
        ])
        let source: ComponentJSON = .object([
            "id":.string(connector.uuidString),"area":.string(area.uuidString),"kind":.string("connector"),
            "entry":.string("library"),"enabled":.bool(true),"installation":.string(installation.uuidString),
            "projects":.array([.string(project.uuidString)]),"version":.number(1)
        ])
        let entry: ComponentJSON = .object([
            "id":.string(view.uuidString),"area":.string(area.uuidString),"kind":.string("view"),
            "entry":.string("pick"),"enabled":.bool(true),"installation":.string(installation.uuidString),
            "projects":.array([.string(project.uuidString)]),"version":.number(1),
            "connector":.string(connector.uuidString),"connectorVersion":.number(1)
        ])
        var actions = [String]()
        let client = ComponentClient(area:area) { payload in
            actions.append(payload["action"]?.stringValue ?? "")
            return .object(["revision":.number(12),"installations":.array([member]),
                            "bindings":.array([source,entry]),"areaEnabled":.bool(true)])
        }
        await client.refresh()
        #expect(client.chatEntries().isEmpty)
        client.chatProject = UUID()
        #expect(client.chatEntries().isEmpty)
        client.chatProject = project
        #expect(client.chatEntries() == [entry])
        #expect(client.pages("view").isEmpty)
        #expect(client.pagePresentation(entry.updating("connectorVersion",.number(2))).needsReview)
        #expect(client.pagePresentation(entry.updating("projects",.array([]))).needsReview)
        #expect(actions == ["catalog"])
        client.invalidate()
        #expect(client.chatEntries().isEmpty)
    }
}
