import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ProjectEditExplicitApprovalTests {
    @Test func explicitAskPausesOrdinaryDirectEditsBeforeAnyWrite() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let change = ChangeApproval(mode: .ask, previous: nil, confirmed: false)
        let app = try await f.service.setApproval(f.chat.id, change: change, device: f.peer)
        let saved = try #require(app.chats.first?.approval)
        #expect(saved.mode == .ask && saved.followsProjectAccess == nil)

        let existing = f.folder.appending(path: "daily.md")
        let added = f.folder.appending(path: "next.md")
        let original = Data("Reading: 20 minutes\n".utf8)
        try original.write(to: existing)
        let tool = try await ProjectEditToolGatewayTests.Tool(f, directive: .init(changes: [.init(kind: .modify, name: "daily.md"), .init(kind: .create, name: "next.md")]))
        let edits = try [tool.edit("daily.md", "Reading: 25 minutes\n"), tool.edit("next.md", "Reading", new: true)]
        await #expect(throws: ApprovalWait.self) { try await tool.execute(edits) }
        let waiting = try await tool.batch()
        let state = await f.service.store.snapshot()
        #expect(state.runs.last?.status == .waiting)
        #expect(waiting.policy == saved.version)
        #expect(!waiting.automatic && waiting.approver == nil && waiting.receipts.isEmpty)
        #expect(waiting.plan.items.map(\.status) == [.pending, .pending])
        #expect(try Data(contentsOf: existing) == original)
        #expect(!FileManager.default.fileExists(atPath: added.path))

        let plan = waiting.plan
        let denied = try await tool.batch(.init(id: plan.id, fingerprint: plan.fingerprint,
                                                sequence: plan.sequence, selected: []))
        #expect(denied.plan.items.map(\.status) == [.denied, .denied])
        #expect(denied.receipts.isEmpty)
        #expect(try Data(contentsOf: existing) == original)
        #expect(!FileManager.default.fileExists(atPath: added.path))
    }

    @Test func returningToProjectAccessRequiresConfirmationAndANewPolicyVersion() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let app = try await f.service.setApproval(f.chat.id, change: .init(mode: .ask, previous: nil,
                                                                          confirmed: false), device: f.owner)
        let version = try #require(app.chats.first?.approval?.version)
        let restore = ChangeApproval(mode: .ask, previous: version, confirmed: true, followsProjectAccess: true)
        await #expect(throws: (any Error).self) {
            try await f.service.setApproval(f.chat.id, change: restore, device: f.peer)
        }
        let changed = try await ChatProjection.$projectEditEnabled.withValue(true) {
            for invalid in [ChangeApproval(mode: .ask, previous: version, confirmed: false, followsProjectAccess: true),
                            ChangeApproval(mode: .full, previous: version, confirmed: true, followsProjectAccess: true)] {
                await #expect(throws: (any Error).self) {
                    try await f.service.setApproval(f.chat.id, change: invalid, device: f.peer)
                }
            }
            let result = try await f.service.setApproval(f.chat.id, change: restore, device: f.peer)
            await #expect(throws: (any Error).self) {
                try await f.service.setApproval(f.chat.id, change: restore, device: f.owner)
            }
            return result
        }
        let saved = try #require(changed.chats.first?.approval)
        #expect(saved.mode == .ask && saved.followsProjectAccess == true && saved.version != version)
        let tool = try await ProjectEditToolGatewayTests.Tool(f, directive: .files(.create, ["next.md"]))
        let edit = try tool.edit("next.md", "Reading", new: true)
        let result = try #require(try await tool.execute([edit]))
        #expect(result.items.map(\.status) == [.verified])
        #expect(try await tool.batch().automatic)
        #expect(try Data(contentsOf: f.folder.appending(path: "next.md")) == Data("Reading".utf8))
    }
}
