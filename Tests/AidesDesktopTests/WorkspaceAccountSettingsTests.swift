import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct WorkspaceAccountSettingsTests {
    let workspace = UUID(), account = UUID(), connection = UUID(), preview = UUID(), installation = UUID()
    let revision = 7

    private var catalog: ComponentJSON {
        .object(["workspaceID": .string(workspace.uuidString), "revision": .number(7), "installations": .array([])])
    }

    private func row(_ id: UUID, _ installation: UUID, status: AccountConnectionStatus = .active) -> AccountConnectionSummary {
        .init(id: id, installation: installation, component: "OneDrive", entry: "files", declaration: "files",
              method: "oauth", name: "Example", scopes: ["read"], owner: nil, paused: false, status: status, bindings: [])
    }

    private func identity(_ id: UUID, provider: String = "Microsoft", category: AccountCategory? = nil,
                          rows: [AccountConnectionSummary] = []) -> WorkspaceAccountSummary {
        .init(id: id, provider: provider, name: "School", paused: false, category: category, expectedExpiry: nil,
              reminderEnabled: false, connections: rows)
    }

    private func payload(_ accounts: [WorkspaceAccountSummary]) throws -> ComponentJSON {
        let directory = WorkspaceAccountDirectory(workspaceID: workspace, revision: revision, accounts: accounts)
        return try JSONDecoder().decode(ComponentJSON.self, from: JSONEncoder().encode(directory))
    }

    @Test func duplicateLabelsAreNeverAuthority() throws {
        let other = UUID(), another = UUID(), disconnected = UUID()
        let a = identity(account, category: .education, rows: [row(connection, installation), row(other, installation),
            row(another, UUID()), row(disconnected, installation, status: .disconnected)])
        let b = identity(UUID(), category: .personal)
        let directory = try AccountsSnapshot(payload([a, b, identity(UUID(), provider: "Google")]),
                                             workspace: workspace, revision: revision)
        #expect(directory.groups(.all).map(\.id) == ["Google", "Microsoft"])
        #expect(directory.groups(.category(.education)).first?.accounts == [a])
        #expect(directory.groups(.uncategorized).first?.id == "Google")
        #expect(directory.account(at: .init(workspace: workspace, destination: .connection(connection))) == a)
        #expect(directory.account(at: .init(workspace: UUID(), destination: .account(account))) == nil)
        #expect(directory.account(at: .init(workspace: workspace, destination: .connection(UUID()))) == nil)
        #expect(a.selectedConnections(in: installation, ids: [connection, other]) == [connection, other])
        #expect(a.selectedConnections(in: installation, ids: [connection, another]) == nil)
        #expect(a.selectedConnections(in: installation, ids: []) == nil)
        #expect(a.selectedConnections(in: installation, ids: [disconnected]) == nil)
        for rows in [[a,a], [a, identity(UUID(), rows: [row(connection, UUID())])]] {
            #expect(throws: ServerError.self) { try AccountsSnapshot(payload(rows), workspace: workspace, revision: revision) }
        }
    }

    @Test func freshDirectoryRejectsStaleForeignAndLegacyHosts() async throws {
        let reply = try payload([identity(account)])
        var action = [String]()
        let feature = ComponentJSON.object(["revision": .number(7)])
        var directories = [reply, reply.updating("revision", .number(6)), reply.updating("workspaceID", .string(UUID().uuidString))]
        let client = ComponentClient(area: nil) { fields in
            let name = try #require(fields["action"]?.stringValue)
            action.append(name)
            if name == "revision" {
                return action.count == 1 ? feature : feature.updating("accountDirectory", .number(1))
            }
            if name == "catalog" { return self.catalog }
            #expect(fields["workspaceID"] == .string(self.workspace.uuidString))
            return try #require(directories.isEmpty ? nil : directories.removeFirst())
        }
        await #expect(throws: ComponentClient.DirectoryError.self) { try await client.loadAccounts(workspace: workspace) }
        #expect(action == ["revision"])
        _ = try await client.loadAccounts(workspace: workspace)
        #expect(action == ["revision", "revision", "catalog", "accounts"])
        await #expect(throws: ServerError.self) { try await client.loadAccounts(workspace: workspace) }
        await #expect(throws: ServerError.self) { try await client.loadAccounts(workspace: workspace) }
        await #expect(throws: ServerError.self) { try await client.loadAccounts(workspace: UUID()) }
    }

    private func scope(_ ids: [UUID]?, at version: Int = 7) -> AccountActionScope {
        AccountActionScope(workspace: workspace, revision: version, account: account, connections: ids)
    }

    @Test func pauseIntentAndFrozenRevision() async throws {
        var commands = [ComponentClient.Payload]()
        let client = ComponentClient(area: nil) { fields in
            if fields["action"] == .string("catalog") { return self.catalog }
            commands.append(fields)
            return .object(["revision": .number(8)])
        }
        await client.refresh()
        try await client.setPaused(true, for: scope(nil))
        try await client.setPaused(false, for: scope([connection]))
        for invalid in [scope([connection], at: 6), scope([]), scope([connection, UUID()]), scope([connection, connection])] {
            await #expect(throws: ServerError.self) { try await client.setPaused(true, for: invalid) }
        }
        #expect(commands.count == 2)
        #expect(commands[0]["paused"] == .bool(true) && commands[0]["connection"] == nil)
        #expect(commands[1]["paused"] == .bool(false) && commands[1]["connection"] == .string(connection.uuidString))
        for command in commands {
            #expect(command["connections"] == nil && command["action"] == .string("pauseAccount"))
            #expect(command["workspaceID"] == .string(workspace.uuidString) && command["revision"] == .number(7))
            #expect(command["account"] == .string(account.uuidString))
        }
    }

    @Test func disconnectAndRemovalRequireFreshExplicitPreview() async throws {
        for remove in [true, false] {
            var commands = [ComponentClient.Payload]()
            let client = ComponentClient(area: nil) { command in
                if command["action"] == .string("catalog") { return self.catalog }
                commands.append(command)
                if command["action"] == .string("accountImpact") {
                    return .object(["preview": .string(self.preview.uuidString), "connections": .number(1),
                        "components": .array([.string("OneDrive")]), "areas": .array([.string("School")]),
                        "bindings": .number(2), "plans": .number(1), "drafts": .number(3), "remoteReferences": .number(4),
                        "submissions": .number(5), "checkpoints": .number(6), "reviews": .number(7),
                        "oauth": .number(1), "manual": .number(0)])
                }
                let result = ComponentJSON.object(["connection": .string(self.connection.uuidString), "provider": .string("unconfirmed")])
                return .object(["id": .string(self.preview.uuidString), "local": .string(remove ? "removed" : "disconnected"),
                    "cleanupPending": .bool(command["action"] != .string("accountCleanup")), "results": .array([result])])
            }
            await client.refresh()
            await #expect(throws: ServerError.self) { try await client.impact(for: scope([]), remove: remove) }
            let review = try await client.impact(for: scope(remove ? nil : [connection]), remove: remove)
            #expect(review.impact.drafts == 3 && review.impact.reviews == 7)
            #expect(commands.count == 1)
            let receipt = try await client.confirm(review)
            #expect(receipt.cleanupPending && receipt.results.first?.provider == .unconfirmed)
            #expect(commands[0]["connections"] == commands[1]["connections"])
            #expect(commands[0]["remove"] == .bool(remove))
            #expect(commands[1]["action"] == .string(remove ? "accountRemove" : "accountDisconnect"))
            #expect(commands[1]["preview"] == .string(preview.uuidString))
            let clean = try await client.retryCleanup(receipt, workspace: workspace, at: revision)
            #expect(!clean.cleanupPending && commands[2]["action"] == .string("accountCleanup"))
            await #expect(throws: ServerError.self) { try await client.retryCleanup(clean, workspace: workspace, at: revision) }
            #expect(commands.count == 3)
        }
    }
}
