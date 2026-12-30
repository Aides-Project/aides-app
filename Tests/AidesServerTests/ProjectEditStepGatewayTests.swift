import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ProjectEditStepGatewayTests {
    private typealias Tool = ProjectEditToolGatewayTests.Tool

    @Test func stepRequiresContinuousFileIdentityAndExactOperation() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let name = "daily.md", file = f.folder.appending(path: name)
        try Data("Day 1. Untouched".utf8).write(to: file)
        let tool = try await Tool(f, directive: .files(.modify, ["daily.md"]))
        let run = tool.claim.run.id
        func send(_ step: Int, _ command: ProjectToolEdit, id: UUID? = nil) async throws -> ProjectEditPlan? {
            try await tool.gateway.runProjectEdits(claim: tool.claim, model: f.model, store: f.service.store,
                operation: id ?? ProjectToolEdit.operation(run: run, step: step), commands: [command], step: step)
        }
        let first = try tool.edit(name, "Day 2. Untouched")
        await #expect(throws: (any Error).self) { try await send(1, first) }
        let plan = try #require(try await send(0, first))
        let second = try tool.edit(name, "Day 3. Untouched")
        await #expect(throws: (any Error).self) { try await send(1, second, id: plan.id) }
        await #expect(throws: (any Error).self) { try await send(2, second) }
        let last = try #require(try await send(1, second))
        #expect(last.items.first?.status == .verified)
        #expect(try await send(0, first) == plan)
        #expect(try await send(1, second) == last)
        await #expect(throws: (any Error).self) { try await send(1, first) }
        // A fresh offer after an equal-byte external replacement cannot
        // silently continue the original series on the new file.
        let bytes = Data("Day 3. Untouched".utf8)
        try bytes.write(to: file, options: .atomic)
        let changed = try tool.edit(name, "Day 4. Untouched")
        await #expect(throws: (any Error).self) { try await send(2, changed) }
        #expect(try Data(contentsOf: file) == bytes)
    }

    @Test func smallEditsThatTogetherEraseTheOriginalRequireANewDecision() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let file = f.folder.appending(path: "daily.md")
        try Data("ABCDEFGHIJKL".utf8).write(to: file)
        let tool = try await Tool(f, directive: .files(.modify, ["daily.md"]))
        let run = tool.claim.run.id
        _ = try #require(try await tool.execute([tool.edit("daily.md", "EFGHIJKL")]))
        let id = try ProjectToolEdit.operation(run: run, step: 1)
        let command = try tool.edit("daily.md", "IJKL")
        await #expect(throws: ApprovalWait.self) {
            try await tool.gateway.runProjectEdits(claim: tool.claim, model: f.model, store: f.service.store,
                                                    operation: id, commands: [command], step: 1)
        }
        let pending = try await f.service.store.routedEditResult(run, device: f.owner).summary
        #expect(pending.reviews.map(\.id) == [id])
        #expect(await f.service.store.snapshot().context.requests[run]?.editWaitID == id)
        #expect(await f.service.store.snapshot().runs.last?.status == .waiting)
        #expect(try Data(contentsOf: file) == Data("EFGHIJKL".utf8))
    }

    @Test func cumulativeBytesIncludeEveryPredecessorButExcludeReplays() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let name = "daily.md", file = f.folder.appending(path: name)
        let padding = String(repeating: "x", count: ProjectEditBudget.directFileBytes - 1)
        try Data((padding + "A").utf8).write(to: file)
        let tool = try await Tool(f, directive: .files(.modify, ["daily.md"]))
        let run = tool.claim.run.id
        func submit(_ step: Int, _ command: ProjectToolEdit) async throws -> ProjectEditPlan? {
            try await tool.gateway.runProjectEdits(claim: tool.claim, model: f.model, store: f.service.store,
                operation: ProjectToolEdit.operation(run: run, step: step), commands: [command], step: step)
        }
        let first = try tool.edit(name, padding + "B")
        let initial = try #require(try await submit(0, first))
        #expect(try await submit(0, first) == initial)
        let second = try #require(try await submit(1, tool.edit(name, padding + "C")))
        #expect(second.items.map(\.status) == [.verified])
        let bytes = (initial.items + second.items).reduce(0) { $0 + $1.beforeBytes + $1.afterBytes }
        #expect(bytes == ProjectEditBudget.directTotalBytes)
        let third = try tool.edit(name, padding + "D")
        await #expect(throws: ApprovalWait.self) { try await submit(2, third) }
        let pending = try await f.service.store.routedEditResult(run, device: f.owner).summary
        #expect(pending.reviews.map(\.id) == [try ProjectToolEdit.operation(run: run, step: 2)])
        #expect(try Data(contentsOf: file) == Data((padding + "C").utf8))
    }
}
