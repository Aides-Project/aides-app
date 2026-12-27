import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ProjectEditBatchInterruptionTests {
    enum Interruption: Sendable { case cancel, revoke, invalid }

    @Test(arguments: [Interruption.cancel, .revoke, .invalid])
    func interruptRunningBatch(_ interruption: Interruption) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let names = (0..<16).map { "chapter\($0).md" }
        let tool = try await ProjectEditToolGatewayTests.Tool(f, prompt: "Create " + names.joined(separator: ", "))
        let text = String(repeating: "x", count: 16_384)
        let commands = try names.map { try tool.edit($0, text, new: true) }
        let running = Task { try await tool.execute(commands) }
        do {
            try await interrupt(tool, names: names, with: interruption)
        } catch {
            running.cancel()
            _ = await running.result
            throw error
        }
        let result = await running.result
        let batch = try await tool.batch()
        let verified = batch.plan.items.filter { $0.status == .verified }
        try #require(!verified.isEmpty)
        if interruption == .invalid {
            #expect(try result.get() == batch.plan)
            #expect(verified.count == names.count)
        } else {
            try #require(verified.count < names.count)
            #expect(throws: (any Error).self) { try result.get() }
            await #expect(throws: (any Error).self) { try await tool.execute(commands) }
            #expect(try await tool.batch() == batch)
            if interruption == .cancel {
                let reply = try await f.service.store.editResult(tool.claim.run.id, device: f.owner).summary
                #expect(Set(reply.files.filter(\.canUndo).map(\.id)) == Set(verified.map(\.id)))
                #expect(batch.plan.items[verified.count].reason == "cancelled")
            }
        }
        #expect(batch.receipts.count == verified.count)
        for item in batch.plan.items {
            let url = f.folder.appending(path: item.name)
            if item.status == .verified {
                #expect(try Data(contentsOf: url) == Data(text.utf8))
                #expect(try ComponentFilePin.choose(url, directory: false) == batch.receipts[item.id]?.pin)
            } else {
                #expect([.failed, .conflict, .skipped].contains(item.status))
                #expect(!FileManager.default.fileExists(atPath: url.path))
            }
        }
    }

    private func interrupt(_ tool: ProjectEditToolGatewayTests.Tool, names: [String],
                           with action: Interruption) async throws {
        let f = tool.f
        let deadline = ContinuousClock.now + .seconds(10)
        let paths = names.map { f.folder.appending(path: $0).path }
        func count() -> Int { paths.filter { FileManager.default.fileExists(atPath: $0) }.count }
        while count() == 0 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
        try #require((1..<names.count).contains(count()))
        switch action {
        case .cancel:
            _ = try await f.service.cancelTask(tool.claim.run.id, deviceID: f.owner)
        case .revoke:
            let grant = tool.grant
            _ = try await f.service.setProjectEditFolder(grant.project, change: .init(
                area: grant.area, target: grant.grantor, previous: grant.binding.revision,
                ticket: nil, access: nil, remove: true), device: f.owner)
        case .invalid:
            await #expect(throws: (any Error).self) {
                try await f.service.cancelTask(tool.claim.run.id, deviceID: UUID())
            }
            await #expect(throws: (any Error).self) {
                try await f.service.cancelTask(UUID(), deviceID: f.owner)
            }
            _ = try await f.service.store.editResult(tool.claim.run.id, device: f.owner)
        }
    }
}
