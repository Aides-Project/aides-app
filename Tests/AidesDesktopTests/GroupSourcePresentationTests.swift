import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct GroupSourcePresentationTests {
    private typealias JSON = ComponentJSON
    private func package(_ area: UUID) -> JSON {
        let entries = ["feishu", "lark"]
        let connectors = Dictionary(uniqueKeysWithValues: entries.map { id -> (String, JSON) in
            let op = JSON.object(["id": .string("read"), "connection": .string(id), "execution": .object([
                "adapter": .string("host"), "profile": .object(["id": .string(id)])])])
            return (id, .object(["operations": .array([op]), "connections": .array([.object(["id": .string(id)])])]))
        })
        return .object(["id": .string(UUID().uuidString), "memberAreas": .array([.string(area.uuidString)]),
            "manifest": .object(["id": .string("lark"), "version": .string("1.0.0"),
                "connectors": .array(entries.map { .object(["id": .string($0), "name": .string("Docs")]) })]),
            "connectors": .object(connectors)])
    }

    @Test func oneExpiredGrantDoesNotHideTheOtherRegionOrAPendingApproval() async {
        let area = UUID(), workspace = UUID(), item = package(area)
        let accounts = ["feishu", "lark"].map { id in
            JSON.object(["id": .string(UUID().uuidString), "installation": item["id"]!, "entry": .string(id),
                         "name": .string("Same")])
        }
        let grants = accounts.map { account in
            JSON.object(["id": .string(UUID().uuidString), "version": .number(2), "area": .string(area.uuidString),
                "kind": .string("connector"), "entry": account["entry"]!, "enabled": .bool(true), "connection": account["id"]!,
                "installation": item["id"]!, "operations": .array([.string("read")])])
        }
        let active = JSON.object(["status": .string("active"), "label": .string("Same")])
        let access = JSON.object([accounts[0].fieldID: active, accounts[1].fieldID: active.updating("status", .string("reauthorizationRequired")).updating("credentialIssue", .string("expired"))])
        let client = ComponentClient(area: area) { request in
            #expect(request["action"] == .string("catalog"))
            return .object(["workspaceID": .string(workspace.uuidString), "memberships": .bool(true),
                "areaEnabled": .bool(true), "revision": .number(2), "bindings": .array(grants),
                "connections": .array(accounts), "accountAccess": access, "installations": .array([item])])
        }
        await client.refresh(force: true)
        #expect(client.availableAccounts == [accounts[0]])
        #expect(client.accountIssue(for: grants[1])?.credentialIssue == .expired)
        #expect(CenterAreaStatus.resolve(item, client: client) == .partial)
        let pending = JSON.object(["binding": grants[0]["id"]!, "area": .string(area.uuidString),
                                   "version": .number(2), "status": .string("waiting")])
        #expect(CenterAreaStatus.resolve(item, client: client, pending: [pending]) == .pending)
        #expect(CenterAreaStatus.resolve(item.updating("generation", .string(UUID().uuidString)), client: client) == .unknown)
        let targets = AccountConnectTarget.targets([item], revision: 2)
        #expect(Set(targets.map(\.id)).count == 2)
        #expect(Set(targets.map { $0.item.sourceTitle($0.entry) }).count == 2)
    }

    @Test func skipNeedsDistinctHostSourcesAndAnActiveChoice() {
        let entries = package(UUID()).serviceEntries
        #expect(entries == ["feishu", "lark"])
        let row = JSON.object(["kind": .string("connector"), "entry": .string("feishu"),
                               "selected": .array([.string("read")]), "status": .string("needsChoice")])
        #expect(GroupSourceChoice.canSkip(row, entries: entries))
        #expect(!GroupSourceChoice.canSkip(row, entries: ["feishu"]))
        #expect(!GroupSourceChoice.canSkip(row.updating("kind", .string("view")), entries: entries))
        #expect(!GroupSourceChoice.canSkip(row.updating("reason", .string("binding")), entries: entries))
        #expect(!GroupSourceChoice.canSkip(row.updating("selected", .array([])), entries: entries))
        #expect(!GroupSourceChoice.canSkip(row.updating("status", .string("disabled")), entries: entries))
    }

    @Test func reconnectNeverWidensOrBorrowsASiblingGrant() {
        let connection = UUID(), installation = UUID().uuidString, origin = "https://open.larksuite.com"
        let prior = JSON.object(["id": .string(connection.uuidString), "installation": .string(installation),
            "method": .string("oauth"), "entry": .string("lark"), "declaration": .string("lark"),
            "origin": .string(origin), "scopes": .array([.string("read"), .string("withdrawn")])])
        func restored(_ rows: [JSON]) -> [String] {
            GroupSourceChoice.restoreScopes(connection, installation: installation, entry: "lark",
                origin: origin, rows: rows, offered: ["read", "write"])
        }
        #expect(restored([prior]) == ["read"])
        #expect(restored([prior, prior]).isEmpty)
        for field in ["id", "installation", "entry", "declaration", "origin", "method"] {
            #expect(restored([prior.updating(field, .string("other"))]).isEmpty)
        }
        #expect(restored([prior.updating("scopes", .array([.string("read"), .string("read")]))]).isEmpty)
    }
}
