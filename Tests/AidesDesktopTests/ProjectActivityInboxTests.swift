import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ProjectActivityInboxTests {
    @MainActor
    final class Fixture {
        typealias JSON = ComponentJSON
        let area = UUID(), project = UUID(), sibling = UUID(), page = UUID(), connector = UUID()
        let workspace = UUID(), key = UUID(), origin = UUID(), target = UUID()
        let proof = String(repeating:"b", count:64)
        var status = "waiting"
        var requests: [ComponentClient.Payload] = []
        var modern = true
        var enabled = true
        var scope: JSON { .string(project.uuidString) }
        lazy var client = ComponentClient(area:area, project:project) { [unowned self] fields in
            try self.reply(fields)
        }

        var catalog: JSON {
            let common: [String:JSON] = ["area":.string(area.uuidString),"installation":.string("fixture"),
                "version":.number(1),"enabled":.bool(enabled),"projects":.array([scope,.string(sibling.uuidString)])]
            let source = JSON.object(common).updating("kind",.string("connector")).updating("id",.string(connector.uuidString))
            let view = JSON.object(common).updating("kind",.string("view")).updating("id",.string(page.uuidString))
                .updating("connector",.string(connector.uuidString)).updating("connectorVersion",.number(1))
                .updating("name",.string("Meetings"))
            return .object(["projectActivity":.bool(modern),"activity":.bool(true),"revision":.number(enabled ? 1 : 2),
                "workspaceID":.string(workspace.uuidString),"bindings":.array([view,source]),"installations":.array([])])
        }

        func reply(_ fields: ComponentClient.Payload) throws -> JSON {
            requests.append(fields)
            #expect(fields["area"] == .string(area.uuidString))
            #expect(fields["project"] == scope)
            let item: JSON = .object(["id":.string(key.uuidString),"area":.string(area.uuidString),"project":scope,
                "binding":.string(page.uuidString),"version":.number(1),"operation":.string("create"),
                "status":.string(status),"summary":.string("create"),"originDevice":.string(origin.uuidString),
                "executionDevice":.string(target.uuidString),"needsReview":.bool(true),
                "expires":.number(Date.now.addingTimeInterval(250).timeIntervalSince1970.rounded())])
            switch fields["action"] {
            case .string("catalog"): return catalog
            case .string("activity"):
                let invalid = [item.updating("project",nil),item.updating("project",.string(sibling.uuidString)),
                               item.updating("version",.number(2))].map { $0.updating("id",.string(UUID().uuidString)) }
                let entries = [item] + invalid
                return .object(["items":.array(status == "waiting" ? entries : []),
                                "recent":.array(status == "waiting" ? [] : entries)])
            case .string("approve"):
                #expect(fields["workspaceID"] == .string(workspace.uuidString))
                #expect(fields["approval"] == item["id"] && fields["binding"] == item["binding"])
                #expect(fields["version"] == item["version"] && fields["input"] == nil && fields["pickup"] == nil)
                if fields["inspect"] == .bool(true) {
                    #expect(fields["allow"] == nil && fields["reviewDigest"] == nil)
                    let detail: JSON = .object(["operation":.string("create"),"target":.string("Calendar"),
                        "effects":.array([.string("create")]),"account":.string(""),"arguments":.string("{}")])
                    return item.updating("review",detail).updating("reviewDigest",.string(proof))
                        .updating("summary",.string("create\ncreate\nCalendar\n\n\n{}"))
                }
                #expect(fields["reviewDigest"] == .string(proof))
                status = fields["allow"] == .bool(true) ? "ok" : "denied"
                return .object(["status":.string(status)])
            default: throw ServerError.invalidResponse
            }
        }

        func open() async -> ComponentReceiptInbox {
            await client.refresh()
            let inbox = ComponentReceiptInbox(client:client)
            await inbox.reload()
            return inbox
        }
    }

    @Test(arguments: [false,true])
    func projectReviewIsBoundToScopeAndInspection(_ allow:Bool) async throws {
        let host = Fixture()
        let inbox = await host.open()
        #expect(inbox.items.count == 1 && inbox.history.isEmpty)
        let row = try #require(inbox.items.first)
        #expect(row.needsReview && row.detail == nil)
        await inbox.decide(row,allow:allow)
        #expect(host.requests.count == 2)
        await inbox.inspect(row)
        let review = try #require(inbox.reviewing)
        await inbox.decide(row,allow:allow,review:review)
        #expect(inbox.items.isEmpty && inbox.history.count == 1)
        #expect(host.requests.filter { $0["allow"] != nil }.count == 1)
        let outcome = await host.client.confirmedStatus(of:.string(host.key.uuidString),for:row.binding)
        #expect(outcome == (allow ? "ok" : "denied"))
    }

    @Test func olderServerAndRevocationCannotFallBackToArea() async throws {
        let legacy = Fixture()
        legacy.modern = false
        let unavailable = await legacy.open()
        #expect(unavailable.message != nil && legacy.requests.count == 1)
        let host = Fixture()
        let inbox = await host.open()
        let row = try #require(inbox.items.first)
        await inbox.inspect(row)
        let review = try #require(inbox.reviewing)
        host.enabled = false
        await host.client.refresh(force:true)
        #expect(inbox.reviewing == nil && inbox.items.isEmpty)
        await inbox.decide(row,allow:true,review:review)
        #expect(host.requests.allSatisfy { $0["allow"] == nil })
    }

    @Test func projectAndAreaTasksOpenOnlyInTheirOwnFeed() {
        let workspace = Workspace(preview:true)
        let area = UUID(), project = Project(name:"Twin",areaID:area), sibling = Project(name:"Twin",areaID:area)
        workspace.state.projects = [project,sibling]
        workspace.state.chats = [nil,project.id,sibling.id].map { Chat(title:"Same",role:.task,projectID:$0,areaID:area) }
        workspace.state.tasks = workspace.state.chats.map {
            var task = RunSummary(title:"Same",chatID:$0.id)
            task.status = .waiting
            return task
        }
        let feed = AreaRunFeed(workspace:workspace,area:area,project:project.id)
        #expect(feed.pending == 1 && feed.rows.first?.chat.id == workspace.state.chats[1].id)
        let areaFeed = AreaRunFeed(workspace:workspace,area:area)
        #expect(areaFeed.pending == 1 && areaFeed.rows.first?.chat.id == workspace.state.chats[0].id)
        workspace.state.projects[0].areaID = UUID()
        #expect(AreaRunFeed(workspace:workspace,area:area,project:project.id).rows.isEmpty)
    }
}
