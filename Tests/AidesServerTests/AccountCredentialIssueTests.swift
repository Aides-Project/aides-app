#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct AccountCredentialIssueTests {
    @Test func authorizationExpiryIsSharedAcrossChoosersAndDirectoryWithoutCredentialMaterial() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await AccountFixture(root)
        let account = try await f.connect()
        let (grant, view) = try await f.bind(account, in: f.area)
        try await f.service.store.update { state in
            var row = try #require(state.components.connections[account.id]?.objectValue)
            row["expiresAt"] = .int(1)
            state.components.connections[account.id] = .object(row)
            state.revise()
        }
        let snapshot = await f.service.store.snapshot()
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: f.service.host.directory))
        let chat = Chat(title: "", role: .task, areaID: f.area.id)
        let options = try gateway.options(OptionsRequest(chat), device: f.remote.id, in: snapshot)
        #expect(!options.options().contains { $0.id == grant.id })
        let issue = try #require(snapshot.unavailableAccountTools(in: options.scope).first)
        #expect(issue.status == .reauthorizationRequired && issue.credentialIssue == .expired)
        let catalog = try await f.manage("catalog", ["area": .id(f.area.id)], as: f.remote.id)
        #expect(catalog["unavailablePages"]?.list == [.id(view.id)])
        let row = try #require(catalog["accountAccess"]?[account.id.uuidString])
        #expect(row["status"] == .string("reauthorizationRequired"))
        #expect(row["credentialIssue"] == .string("expired") && row["expiresAt"] == nil)
        let directory = try await f.manage("accounts", ["workspaceID": .id(account.workspace)], as: f.remote.id)
        let data = try JSONEncoder().encode(directory)
        let decoded = try JSONDecoder().decode(WorkspaceAccountDirectory.self, from: data)
        let connection = try #require(decoded.accounts.flatMap(\.connections).first)
        #expect(connection.id == account.id && connection.credentialIssue == .expired)
        let bytes = try data + JSONEncoder().encode(issue) + JSONEncoder().encode(row)
        for value in [account.subject, account.generation.uuidString, "synthetic-access"] {
            #expect(bytes.range(of: Data(value.utf8)) == nil)
        }
        #expect(snapshot.credentialIssue(account.id, status: .paused) == nil)
        #expect(snapshot.credentialIssue(account.id, status: .disconnected) == nil)
        // The legacy status operation may still explain a local expiry.
        // The business operation must fail before contacting the service.
        #expect(throws: ComponentAdapterError.denied) { try snapshot.requireActiveConnection(account.id) }
        await #expect(throws: ComponentAdapterError.denied) { try await f.call(view, "list") }
    }
}
#endif
