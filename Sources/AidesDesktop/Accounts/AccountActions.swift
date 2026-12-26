import AidesCore
import Foundation

/// A scope is frozen when opened. An empty component selection is never
/// converted to the wire protocol's whole-account operation.
struct AccountActionScope: Equatable {
    let workspace: UUID
    let revision: Int
    let account: UUID
    let connections: [UUID]?

    func fields() throws -> ComponentClient.Payload {
        var fields: ComponentClient.Payload = [
            "workspaceID": .string(workspace.uuidString), "revision": .number(Double(revision)),
            "account": .string(account.uuidString)
        ]
        if let connections {
            guard !connections.isEmpty, Set(connections).count == connections.count else {
                throw ServerError.invalidResponse
            }
            fields["connections"] = .array(connections.map { .string($0.uuidString) })
        }
        return fields
    }
}

struct AccountImpact: Decodable {
    struct NextcloudPassword: Decodable {
        let connection: UUID
        let entry, name: String
    }
    var nextcloud: [NextcloudPassword]?
    var xero: [XeroGrant]?
    var xeroCanRevokeAll: Bool?
    let preview: UUID
    let connections: Int
    let components, areas: [String]
    let resourceSelections: Int?
    let bindings, plans, drafts, remoteReferences, submissions, checkpoints, reviews, oauth, manual: Int

    func validate(_ scope: AccountActionScope) throws {
        try validateXero(scope)
        let passwords = nextcloud ?? []
        guard passwords.count <= connections, Set(passwords.map(\.connection)).count == passwords.count,
              passwords.allSatisfy({ row in
                  ComponentServiceSource.source(row.entry)?.requiresNextcloudLogin == true &&
                      (scope.connections?.contains(row.connection) ?? true)
              }), connections >= 0, scope.connections.map({ $0.count == connections }) ?? true,
              [bindings, plans, drafts, remoteReferences, submissions, checkpoints, reviews, oauth, manual, resourceSelections ?? 0]
                .allSatisfy({ $0 >= 0 }) else { throw ServerError.invalidResponse }
    }
}

struct AccountActionReview {
    let scope: AccountActionScope
    let remove: Bool
    let impact: AccountImpact
}

struct AccountActionReceipt: Decodable, Identifiable, Equatable {
    enum Local: String, Decodable { case disconnected, removed }
    enum Provider: String, Decodable { case accepted, unsupported, unconfirmed, notRequested, manual }
    struct Outcome: Decodable, Equatable {
        let connection: UUID
        let provider: Provider
        var nextcloud: Bool?
        var xero: Bool?
    }

    let id: UUID
    let local: Local
    let cleanupPending: Bool
    var results: [Outcome]
}

extension ComponentClient {
    private func requireAccountCatalog(_ workspace: UUID, at expected: Int) throws {
        guard !busy, area == nil, revision == expected,
              UUID(uuidString: catalog?.text("workspaceID") ?? "") == workspace else {
            throw ServerError.invalidResponse
        }
    }

    func setPaused(_ paused: Bool, for scope: AccountActionScope) async throws {
        try requireAccountCatalog(scope.workspace, at: scope.revision)
        var fields = try scope.fields()
        if let ids = scope.connections {
            guard ids.count == 1 else { throw ServerError.invalidResponse }
            fields["connection"] = .string(ids[0].uuidString)
            fields["connections"] = nil
        }
        fields["paused"] = .bool(paused)
        let result = try await change("pauseAccount", fields, at: scope.revision)
        guard result["revision"]?.intValue != nil else { throw ServerError.invalidResponse }
    }

    func impact(for scope: AccountActionScope, remove: Bool) async throws -> AccountActionReview {
        try requireAccountCatalog(scope.workspace, at: scope.revision)
        var fields = try scope.fields()
        fields["remove"] = .bool(remove)
        let response = try await request("accountImpact", fields)
        let impact = try JSONDecoder().decode(AccountImpact.self, from: JSONEncoder().encode(response))
        try impact.validate(scope)
        return AccountActionReview(scope: scope, remove: remove, impact: impact)
    }

    func confirm(_ review: AccountActionReview, xeroRevocationPreview: UUID? = nil) async throws -> AccountActionReceipt {
        let scope = review.scope
        try requireAccountCatalog(scope.workspace, at: scope.revision)
        try review.impact.validate(scope)
        var fields = try scope.fields()
        fields["preview"] = .string(review.impact.preview.uuidString)
        if let xeroRevocationPreview {
            guard review.impact.canRevokeXero, xeroRevocationPreview == review.impact.preview
            else { throw ServerError.invalidResponse }
            fields["xeroRevokeAll"] = .bool(true)
        }
        let response = try await change(review.remove ? "accountRemove" : "accountDisconnect", fields, at: scope.revision)
        var receipt = try JSONDecoder().decode(AccountActionReceipt.self, from: JSONEncoder().encode(response))
        guard receipt.id == review.impact.preview, receipt.local == (review.remove ? .removed : .disconnected),
              receipt.results.count == review.impact.connections,
              Set(receipt.results.map(\.connection)).count == receipt.results.count,
              scope.connections.map({ Set($0) == Set(receipt.results.map(\.connection)) }) ?? true
        else { throw ServerError.invalidResponse }
        try review.impact.verifyXeroReceipt(receipt.results, requested: xeroRevocationPreview != nil)
        for password in review.impact.nextcloud ?? [] {
            guard let index = receipt.results.firstIndex(where: { $0.connection == password.connection }) else {
                throw ServerError.invalidResponse
            }
            receipt.results[index].nextcloud = true
        }
        return receipt
    }

    func retryCleanup(_ receipt: AccountActionReceipt, workspace: UUID, at expected: Int) async throws -> AccountActionReceipt {
        try requireAccountCatalog(workspace, at: expected)
        guard receipt.cleanupPending else { throw ServerError.invalidResponse }
        let response = try await change("accountCleanup", [
            "workspaceID": .string(workspace.uuidString), "receipt": .string(receipt.id.uuidString)
        ], at: expected)
        let result = try JSONDecoder().decode(AccountActionReceipt.self, from: JSONEncoder().encode(response))
        guard result.id == receipt.id, result.local == receipt.local else { throw ServerError.invalidResponse }
        return result
    }

    func accountReceipts(workspace: UUID, at expected: Int) async throws -> [AccountActionReceipt] {
        struct Response: Decodable { let receipts: [AccountActionReceipt] }
        try requireAccountCatalog(workspace, at: expected)
        let response = try await request("accountReceipts", ["workspaceID": .string(workspace.uuidString)])
        return try JSONDecoder().decode(Response.self, from: JSONEncoder().encode(response)).receipts
    }
}
