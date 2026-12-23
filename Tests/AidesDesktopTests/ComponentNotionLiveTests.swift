#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct ComponentNotionLiveTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_NOTION_FIXTURE"] != nil))
    func pairedClientAndHostRespectOneExplicitTarget() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_NOTION_FIXTURE"])
        let f = try JSONDecoder().decode(ComponentCredentialFixture.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        let host = try f.client(f.host), peer = try f.client(f.peer)
        await host.refresh()
        await peer.refresh()
        let workspace = ComponentJSON.string(f.workspaceID.uuidString)
        for client in [host,peer] {
            try #require(client.catalog?["workspaceID"] == workspace && client.connections.isEmpty &&
                         client.bindings.isEmpty && client.installations.map(\.fieldID) == [f.installation.uuidString])
        }
        let package = try #require(host.installations.first)
        let connector = try #require(package["connectors"]?["notion"])
        let choices = ComponentAccountDraft.declarations(connector)
        let operations = connector.items("operations")
        try #require(NotionConnection.matches(entry: "notion", choices: choices) && operations.count == 9)
        var grants: [ComponentJSON] = []
        for source in [false,true] {
            let subject = UUID().uuidString.lowercased()
            let draft = ComponentAccountDraft(name: "Studio", declaration: "notion", subject: subject,
                scopeText: source ? "content.read, content.update" : "content.read, content.insert")
            var registration = try #require(draft.fields(installation: package.fieldID, entry: "notion",
                choices: choices, replacing: nil))
            registration["workspaceID"] = workspace
            registration["secret"] = .string("synthetic-internal-" + UUID().uuidString)
            let revision = try #require(host.revision)
            if !source {
                var foreign = registration
                foreign["workspaceID"] = .string(UUID().uuidString)
                await #expect(throws: ServerError.self) { try await peer.change("connect", foreign, at: revision) }
                #expect(peer.connections.isEmpty)
            }
            let creator = source ? host : peer
            let result = try await creator.change("connect", registration, at: revision)
            await host.refresh(force: true)
            let account = try #require(host.connections.first { $0["id"] == result["connection"] })
            grants.append(account)
            let status = try await host.accountReview(account, workspace: f.workspaceID, at: try #require(host.revision))
            #expect(status.status == .connected && status.allowsReplacement)
            #expect(account["subject"] == nil && account["secret"] == nil)
            var binding = BindingDraft(area: f.area, installation: package.fieldID, kind: "connector", entry: choices[0])
            binding.selectNotionAccount(account.fieldID)
            var target = NotionTarget()
            target.select(source ? .source : .page)
            target.edit(\.workspace, subject)
            if source { target.edit(\.database, UUID().uuidString.lowercased()) }
            target.edit(\.item, UUID().uuidString.lowercased())
            binding.selectNotionTarget(target)
            let allowed = binding.notionOperations(operations, account: account)
            #expect(allowed == (source ? ["schema","query","editproperty"] : ["page","blocks","append","createpage"]))
            let selected = source ? ["schema","query"] : ["page","blocks"]
            binding.value = binding.value.updating("operations", .array(selected.map(ComponentJSON.string)))
            try await host.change("bind", ["binding": binding.value], at: try #require(host.revision))
            await peer.refresh(force: true)
            let row = try #require(peer.bindings.first { $0.text("connection") == account.fieldID })
            #expect(row.strings("resources") == [target.selector] && Set(row.strings("operations")) == Set(selected))
            #expect(!row.flag("eligible") && row.flag("enabled"))
            #expect(peer.bindingSource(row).contains(target.item))
            #expect(peer.catalog?.prettyJSON.contains("synthetic-internal-") == false)
        }
        #expect(grants[0].fieldID != grants[1].fieldID && peer.bindings.count == 2)
        let reduced = ComponentAccountDraft(scopeText: "content.read")
        var replacement = try #require(reduced.fields(installation: package.fieldID, entry: "notion", choices: choices, replacing: grants[0]))
        replacement["workspaceID"] = workspace
        replacement["secret"] = .string("synthetic-internal-" + UUID().uuidString)
        let before = try #require(peer.revision)
        try await peer.change("rotateAccount", replacement, at: before)
        await #expect(throws: ServerError.self) { try await host.change("rotateAccount", replacement, at: before) }
        await host.refresh(force: true)
        #expect(host.connections.first { $0.fieldID == grants[0].fieldID }?.strings("scopes") == ["content.read"])
        #expect(host.catalog?.prettyJSON.contains("synthetic-internal-") == false)
        #expect(peer.bindings.filter { $0.flag("enabled") }.map { $0.text("connection") } == [grants[1].fieldID])
        for (index, grant) in grants.enumerated() {
            let manager = index == 0 ? host : peer
            await manager.refresh(force: true)
            let live = try #require(manager.connections.first { $0.fieldID == grant.fieldID })
            _ = try await manager.disconnectAccount(live, at: try #require(manager.revision), workspace: f.workspaceID)
        }
        await peer.refresh(force: true)
        #expect(peer.connections.isEmpty && !peer.bindings.contains { $0.flag("enabled") })
    }
}
#endif
