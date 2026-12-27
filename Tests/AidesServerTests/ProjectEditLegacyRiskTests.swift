import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ProjectEditLegacyRiskTests {
    @Test func privateItemsAreNeverProjectedByTheOldReview() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (gateway, state, run) = try await f.editContext()
        let original = f.folder.appending(path: "config.json")
        let bytes = Data(#"{"api_key":"synthetic-test-only"}"#.utf8)
        try bytes.write(to: original)
        let record = try f.editPlan([
            .init(kind: .modify, name: "config.json", text: "replacement"),
            .init(kind: .create, name: "notes.txt", text: "password: synthetic-test-only"),
            .init(kind: .create, name: "AGENTS.md", text: "Manual review only")
        ], gateway: gateway, state: state, run: run)
        #expect(record.plan.items.map(\.status) == [.unavailable, .unavailable, .pending])
        #expect(record.plan.items.prefix(2).allSatisfy { $0.before == nil && $0.after == nil })
        #expect(!String(decoding: try AppJSON.encoder().encode(record.plan), as: UTF8.self).contains("synthetic-test-only"))
        #expect(try Data(contentsOf: original) == bytes)
        #expect(record.approver == nil && record.decision == nil)
    }

    @Test func oldReviewKeepsBlockedRowsEmptyWithoutSuppressingSafeSiblings() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (gateway, state, run) = try await f.editContext()
        let original = f.folder.appending(path: "client-secrets.json")
        let bytes = Data(#"{"sample":1}"#.utf8)
        try bytes.write(to: original)
        try bytes.write(to: f.folder.appending(path: "move.json"))
        var record = try f.editPlan([
            .init(kind: .modify, name: "client-secrets.json", text: "{}"),
            .init(kind: .move, name: "move.json", destination: "client-secrets.prod.json"),
            .init(kind: .create, name: "Directory.Build.props", text: "<Project/>")
        ], gateway: gateway, state: state, run: run)
        let plan = try gateway.reviewEdits(record, device: f.peer, state: state)
        #expect(plan.items.map(\.status) == [.unavailable, .unavailable, .pending])
        #expect(plan.items.prefix(2).allSatisfy { $0.before == nil && $0.after == nil })
        let rejected = ProjectEditDecision(id: plan.id, fingerprint: plan.fingerprint,
                                           sequence: 1, selected: plan.items.map(\.id))
        #expect(throws: (any Error).self) {
            try gateway.decideEdits(rejected, record: &record, device: f.peer, state: state)
        }
        #expect(try Data(contentsOf: original) == bytes)
        #expect(record.decision == nil)
    }

    @Test func sealedPreUpgradeRecordsCannotDiscloseOrWriteBlockedItems() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (gateway, state, run) = try await f.editContext()
        for (name, text) in [("client-secrets.json", "{}"), ("example.json", "password: synthetic-test-only")] {
            var record = try f.editPlan([.init(kind: .create, name: "example.json", text: "{}")],
                                        gateway: gateway, state: state, run: run)
            // Reproduce a host record from before these names or bytes were
            // screened. Both the proposal and decision have valid old seals.
            let id = record.plan.items[0].id
            record.plan.items[0] = .init(id: id, kind: .create, name: name, destination: nil,
                before: nil, after: text, beforeDigest: nil, afterDigest: LocalImport.digest(Data(text.utf8)),
                beforeBytes: 0, afterBytes: text.utf8.count, status: .pending)
            record.plan.fingerprint = try record.proposalSeal()
            let decision = ProjectEditDecision(id: record.plan.id, fingerprint: record.plan.fingerprint,
                                               sequence: 1, selected: [id])
            #expect(throws: (any Error).self) { try gateway.reviewEdits(record, device: f.peer, state: state) }
            #expect(throws: (any Error).self) {
                try gateway.decideEdits(decision, record: &record, device: f.peer, state: state)
            }
            #expect(record.decision == nil)
            record.approver = f.peer
            record.decision = decision
            record.plan.sequence = 2
            record.plan.fingerprint = try record.approvalSeal()
            #expect(throws: (any Error).self) { try gateway.dispatchEdit(id, record: &record, state: state) }
            #expect(!FileManager.default.fileExists(atPath: f.folder.appending(path: name).path))
        }
    }
}
