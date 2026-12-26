import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct GroupXeroUIRetirementTests {
    private let connection = UUID(), workspace = UUID(), preview = UUID(), account = UUID()
    private var scope: AccountActionScope {
        AccountActionScope(workspace: workspace, revision: 2, account: account, connections: [connection])
    }

    private var grant: ComponentJSON {
        .object(["connection": .string(connection.uuidString), "entry": .string("xero"), "name": .string("Demo")])
    }

    private var impact: ComponentJSON {
        .object(["preview": .string(preview.uuidString), "connections": .number(1),
            "components": .array([]), "areas": .array([]), "bindings": .number(0), "plans": .number(0),
            "drafts": .number(0), "remoteReferences": .number(0), "submissions": .number(0),
            "checkpoints": .number(0), "reviews": .number(0), "oauth": .number(1), "manual": .number(0),
            "xeroCanRevokeAll": .bool(true), "xero": .array([grant])])
    }

    private func decode(_ input: ComponentJSON) throws -> AccountImpact {
        try JSONDecoder().decode(AccountImpact.self, from: JSONEncoder().encode(input))
    }

    @Test func impactRequiresTheSelectedLiveXeroGrant() throws {
        let valid = try decode(impact)
        try valid.validate(scope)
        #expect(!valid.canRevokeXero)
        let selected = AccountConnectionSummary(id: connection, installation: UUID(), component: "Xero",
            entry: "xero", declaration: "xero", method: "oauth", name: "Demo", scopes: ["invoices.read"],
            owner: nil, paused: false, status: .active, bindings: [])
        #expect(valid.matchesXero([selected], connections: [.object(["id": .string(connection.uuidString)])]))
        #expect(!valid.matchesXero([selected], connections: [.object(["id": .string(UUID().uuidString)])]))
        #expect(!valid.matchesXero([], connections: [.object(["id": .string(connection.uuidString)])]))
        for malformed in [
            impact.updating("xeroCanRevokeAll", nil), impact.updating("xero", nil),
            impact.updating("xero", .array([grant, grant])),
            impact.updating("xero", .array([grant.updating("entry", .string("other"))])),
            impact.updating("xero", .array([grant.updating("connection", .string(UUID().uuidString))]))
        ] {
            #expect(throws: (any Error).self) { try decode(malformed).validate(scope) }
        }
        let accepted = AccountActionReceipt.Outcome(connection: connection, provider: .accepted, xero: true)
        #expect(throws: (any Error).self) { try valid.verifyXeroReceipt([accepted], requested: false) }
        #expect(throws: (any Error).self) { try valid.verifyXeroReceipt([], requested: true) }
    }

    #if DEBUG
    enum Mode: CaseIterable { case local, remove, revoke, blockedSibling, stalePreview, unconfirmed }

    @Test(arguments: Mode.allCases)
    func onlyCurrentExplicitConsentCanRevokeAllOrganisations(_ mode: Mode) async throws {
        let requested = mode == .revoke || mode == .unconfirmed
        var writes = 0
        let client = ComponentClient(area: nil) { input in
            switch input["action"] {
            case .string("catalog"):
                return .object(["workspaceID": .string(workspace.uuidString), "revision": .number(2),
                                "installations": .array([])])
            case .string("accountImpact"):
                #expect(input["connections"] == .array([.string(connection.uuidString)]))
                #expect(input["xeroRevokeAll"] == nil)
                return impact.updating("xeroCanRevokeAll", .bool(mode != .blockedSibling))
            case .string("accountDisconnect"), .string("accountRemove"):
                writes += 1
                #expect(input["action"] == .string(mode == .remove ? "accountRemove" : "accountDisconnect"))
                #expect(input["preview"] == .string(preview.uuidString))
                #expect(input["xeroRevokeAll"] == (requested ? .bool(true) : nil))
                let provider = mode == .unconfirmed ? "unconfirmed" : (requested ? "accepted" : "notRequested")
                return .object(["id": .string(preview.uuidString), "local": .string(mode == .remove ? "removed" : "disconnected"),
                    "cleanupPending": .bool(false), "results": .array([.object([
                        "connection": .string(connection.uuidString), "provider": .string(provider), "xero": .bool(true)])])])
            default: throw ServerError.invalidResponse
            }
        }
        await client.refresh(force: true)
        try await XeroAppLink.$fixtureClientID.withValue(String(repeating: "B", count: 32)) {
            let review = try await client.impact(for: scope, remove: mode == .remove)
            if mode == .blockedSibling || mode == .stalePreview {
                let stale = mode == .stalePreview ? UUID() : preview
                await #expect(throws: ServerError.self) { try await client.confirm(review, xeroRevocationPreview: stale) }
                #expect(writes == 0)
            } else {
                let result: AccountActionReceipt
                if requested { result = try await client.confirm(review, xeroRevocationPreview: preview) }
                else { result = try await client.confirm(review) }
                let row = try #require(result.results.first)
                #expect(row.revocationLabel.contains("Xero"))
                #expect(row.provider == (mode == .unconfirmed ? .unconfirmed : (requested ? .accepted : .notRequested)))
                #expect(writes == 1)
            }
        }
    }
    #endif
}
