import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct NextcloudRetirementTests {
    @Test func onlyPreviewedPasswordsAndIndependentOutcomes() async throws {
        let id = UUID(), account = UUID(), workspace = UUID(), preview = UUID()
        let scope = AccountActionScope(workspace: workspace, revision: 9, account: account, connections: [id])
        let client = ComponentClient(area: nil) { input in
            switch input["action"] {
            case .string("catalog"):
                return .object(["workspaceID": .string(workspace.uuidString), "revision": .number(9),
                    "installations": .array([])])
            case .string("accountImpact"):
                #expect(input["connections"] == .array([.string(id.uuidString)]))
                return .object(["preview": .string(preview.uuidString), "connections": .number(1),
                    "components": .array([]), "areas": .array([]), "bindings": .number(0), "plans": .number(0),
                    "drafts": .number(0), "remoteReferences": .number(0), "submissions": .number(0),
                    "checkpoints": .number(0), "reviews": .number(0), "oauth": .number(0), "manual": .number(0),
                    "nextcloud": .array([.object(["connection": .string(id.uuidString),
                                                 "entry": .string("caldav"), "name": .string("Work")])])])
            case .string("accountDisconnect"):
                #expect(input["preview"] == .string(preview.uuidString))
                return .object(["id": .string(preview.uuidString), "local": .string("disconnected"),
                    "cleanupPending": .bool(false), "results": .array([.object([
                        "connection": .string(id.uuidString), "provider": .string("unconfirmed")])])])
            default: throw ServerError.invalidResponse
            }
        }
        await client.refresh(force: true)
        let review = try await client.impact(for: scope, remove: false)
        #expect(review.impact.nextcloud?.first?.connection == id)
        let sibling = AccountActionScope(workspace: workspace, revision: 9, account: account, connections: [UUID()])
        #expect(throws: (any Error).self) { try review.impact.validate(sibling) }
        let receipt = try await client.confirm(review)
        #expect(receipt.local == .disconnected)
        let row = try #require(receipt.results.first)
        #expect(row.provider == .unconfirmed)
        #expect(row.revocationLabel.contains("Nextcloud"))
    }

    @Test func passwordReplacementExcludedWithoutChangingManualWebDAV() {
        for entry in ["nextcloud","caldav","carddav","webdav"] {
            let sample: ComponentJSON = .object(["entry": .string(entry), "declaration": .string(entry),
                "origin": .string("https://" + entry + ".invalid"), "method": .string("appPassword")])
            #expect(sample.allowsCredentialReplacement == (entry == "webdav"))
        }
    }
}
