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
}
