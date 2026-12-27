import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct AccountEntryTests {
    private typealias JSON = ComponentJSON
    @MainActor private final class Catalog {
        var value: JSON
        init(_ value: JSON) { self.value = value }
    }
    private let workspace = UUID(), area = UUID(), installation = UUID()
    private let account = UUID(), connector = UUID(), widget = UUID(), view = UUID()
    private let peer = UUID(), other = UUID(), otherWidget = UUID()
    private func id(_ value: UUID) -> JSON { .string(value.uuidString) }

    private func catalog(_ status: AccountConnectionStatus, revision: Int, pending: Bool = false) -> JSON {
        let blocked = status != .active || pending
        func connection(_ key: UUID) -> JSON {
            .object(["id":id(key),"entry":.string("example"),"name":.string("Same"),
                     "installation":id(installation)])
        }
        func source(_ key: UUID, _ connection: UUID, _ enabled: Bool) -> JSON {
            .object(["id":id(key),"entry":.string("example"),"connection":id(connection),
                     "installation":id(installation),"kind":.string("connector"),"version":.number(2),
                     "enabled":.bool(enabled),"area":id(area),"projects":.array([])])
        }
        func page(_ key: UUID, _ link: UUID, _ kind: String, _ enabled: Bool, _ order: Int) -> JSON {
            .object(["id":id(key),"entry":.string("panel"),"name":.string("Panel"),"connector":id(link),
                     "connectorVersion":.number(2),"area":id(area),"projects":.array([]),
                     "installation":id(installation),"kind":.string(kind),"version":.number(Double(revision)),
                     "widgetLayout":.object(["order":.number(Double(order)),"name":.string("Study")]),
                     "configuredEnabled":.bool(true),"enabled":.bool(enabled)])
        }
        let rows = [source(connector,account,!blocked),source(other,peer,true),
                    page(view,connector,"view",!blocked,0),page(otherWidget,other,"widget",true,1),
                    page(widget,connector,"widget",!blocked,0)]
        let school: JSON = .object(["status":.string(status.rawValue),"label":.string("School · Same"),
                                    "pendingRecovery":.bool(pending)])
        return .object(["areaEnabled":.bool(true),"memberships":.bool(true),"workspaceID":id(workspace),
                        "revision":.number(Double(revision)),"widgetRevision":.number(1),
                        "installations":.array([.object(["id":id(installation),"memberAreas":.array([id(area)])])]),
                        "bindings":.array(rows),"connections":.array(status == .disconnected ?
                            [connection(peer)] : [connection(account),connection(peer)]),
                        "unavailablePages":.array(blocked ? [id(widget),id(view)] : []),
                        "accountAccess":.object([account.uuidString:school,peer.uuidString:.object([
                            "status":.string("active"),"label":.string("Personal · Same")])])])
    }

    @Test(arguments: [AccountConnectionStatus.paused,.disconnected,.reauthorizationRequired,.active])
    func retainedPagesAreNeverActionTargets(_ status: AccountConnectionStatus) async throws {
        let initial = catalog(status,revision:1,pending:status == .active)
        var calls = 0
        let client = ComponentClient(area:area) { fields in
            calls += 1
            #expect(fields["action"] == .string("catalog"))
            return initial
        }
        await client.refresh()
        let cards = client.displayPages("widget")
        #expect(cards.map(\.fieldID) == [widget.uuidString,otherWidget.uuidString])
        let frozen = try #require(cards.first)
        #expect(client.pages("widget").map(\.fieldID) == [otherWidget.uuidString])
        #expect(client.pages("view").isEmpty)
        #expect(client.destinations().map(\.id) == [view.uuidString])
        let layout = client.widgetLayout
        #expect(layout.grid?.visible.first?.id == widget.uuidString && layout.name(widget.uuidString) == "Study")
        #expect(!layout.canEdit)
        let issue = try #require(client.accountIssue(for:frozen))
        #expect(issue.status == status && issue.connection == account && issue.workspace == workspace)
        #expect(issue.label == "School · Same")
        #expect(client.pagePresentation(frozen).needsReview)
        #expect(throws: CancellationError.self) { try client.visibleWidget(matching:frozen) }
        await #expect(throws: (any Error).self) { try await client.pageRequest("page",binding:frozen) }
        #expect(calls == 1)
        #expect(client.availableAccounts.map(\.fieldID).contains(account.uuidString) == (status == .active))
        #expect(client.availableAccounts.map(\.fieldID).contains(peer.uuidString))
        client.invalidate()
        #expect(client.accountIssue(for:frozen) == nil && client.displayPages("widget").isEmpty)
    }

    @Test func delayedReplyAndPreviousWorkspaceCannotRestoreContent() async throws {
        let current = Catalog(catalog(.active,revision:1))
        var waiting: CheckedContinuation<JSON,Never>?
        let client = ComponentClient(area:area) { input in
            if input["action"] == .string("catalog") { return current.value }
            return await withCheckedContinuation { waiting = $0 }
        }
        await client.refresh()
        let old = try #require(client.pages("view").first)
        let first = client.epoch
        let read = Task { try await client.pageRequest("page",binding:old) }
        for _ in 0..<500 where waiting == nil { await Task.yield() }
        let response = try #require(waiting)
        current.value = catalog(.paused,revision:2)
        await client.refresh(force:true)
        #expect(client.epoch != first)
        response.resume(returning:.object(["content":.string("private")]))
        await #expect(throws: CancellationError.self) { try await read.value }
        let pausedPage = try #require(client.displayPages("view").first)
        #expect(client.accountIssue(for:pausedPage)?.connection == account)
        current.value = catalog(.active,revision:3)
        await client.refresh(force:true)
        let resumed = try #require(client.pages("view").first)
        #expect(resumed.fieldID == old.fieldID && resumed["version"] != old["version"])
        #expect(client.accountIssue(for:pausedPage) == nil && client.accountIssue(for:resumed) == nil)
        await #expect(throws: CancellationError.self) { try await client.pageRequest("page",binding:old) }
        client.invalidate()
        #expect(client.availableAccounts.isEmpty)
    }

    @Test func legacyHostAndMalformedAccountTableDiffer() async throws {
        let current = Catalog(catalog(.active,revision:1).updating("accountAccess",nil))
        let client = ComponentClient(area:area) { _ in current.value }
        await client.refresh()
        #expect(client.pages("widget").count == 2)
        current.value = current.value.updating("accountAccess",.object([:]))
        await client.refresh(force:true)
        #expect(client.pages("widget").isEmpty && client.availableAccounts.isEmpty)
    }
}

extension AccountEntryTests {
    @Test func recordOfferIsNeverReattachedToANewRevisionOrSession() throws {
        let workspace = Workspace(preview:true)
        let chat = Chat(title:"Draft",role:.task,areaID:area)
        let local = try #require(workspace.state.chatModels.first(where: { $0.kind.isLocal }))
        let target = try #require(ChatTurnTarget(workspace,chat:chat,model:local))
        let options = ContextOptions(revision:7,items:[])
        let preview = ComponentJSON.object(["preview":.string("private row")])
        var record = ChatDocumentRequest(document:UUID(),version:0,chatID:chat.id,offer:preview,
                                         offerSession:target.session,offerRevision:7)
        #expect(record.currentOffer(for:target,options:options) == preview)
        #expect(record.currentOffer(for:target,options:ContextOptions(revision:8,items:[])) == nil)
        record.offerSession = nil
        #expect(record.currentOffer(for:target,options:options) == nil)
    }
}
