#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension FileSaveFixture {
    func copyStatus(_ id: UUID, device: UUID? = nil, wait: Bool = true) async throws -> FileCopyReply {
        let workspace = try #require(await service.store.snapshot().workspaceID)
        for _ in 0..<150 {
            let status = try await service.fileCopy(.status(workspace:workspace,id:id),device:device ?? second)
            if !wait || !status.status.running { return status }
            try await Task.sleep(for:.milliseconds(20))
        }
        throw AppleFailure.timeout
    }
}

struct FileCopyGatewayTests {
    @Test func filteredSingleDecisionAndVerifiedDestination() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await FileSaveFixture.make(root,grants:["list","read","transfer"])
        let plan = try await f.copyPlan(), workspace = plan.source.workspace
        let destination = f.output.appending(path:plan.name)
        let first = try await f.service.fileCopy(.prepare(plan),device:f.second)
        let id = try #require(first.id)
        let original = try #require(first.review)
        #expect(first.status == .waiting && original.destination == "output")
        #expect(!FileManager.default.fileExists(atPath:destination.path))
        let inbox = FileCopyRequest.pending(workspace:workspace,area:f.page.area,project:nil)
        #expect(try await f.service.fileCopy(inbox,device:f.first).pending == [id])
        let decision = FileCopyRequest.approve(workspace:workspace,id:id,approval:original.approval)
        await #expect(throws:(any Error).self) { try await f.service.fileCopy(decision,device:f.first) }
        let separate = try await f.service.fileCopy(.status(workspace:workspace,id:id),device:f.first)
        let proof = try #require(separate.review?.approval)
        let vote = FileCopyRequest.approve(workspace:workspace,id:id,approval:proof)
        async let a = try? f.service.fileCopy(vote,device:f.first)
        async let b = try? f.service.fileCopy(vote,device:f.first)
        let votes = await [a,b]
        #expect(votes.compactMap { $0 }.count == 1)
        #expect(try await f.copyStatus(id).status == .verified)
        #expect(try Data(contentsOf:f.folder.appending(path:"a.txt")) == Data("abd".utf8))
        #expect(try Data(contentsOf:destination) == Data("abd".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath:f.output.path) == [plan.name])
        await #expect(throws:(any Error).self) { try await f.service.fileCopy(vote,device:f.first) }
        #expect(try await f.service.fileCopy(inbox,device:f.second).recent == [id])
        let restored = try await AidesService(host:f.service.host)
        let restoredStatus = try await restored.fileCopy(.status(workspace:workspace,id:id),device:f.second)
        #expect(restoredStatus.status == .verified && restoredStatus.review == nil)
        await #expect(throws:(any Error).self) { try await restored.fileCopy(vote,device:f.first) }
        await #expect(throws:ComponentAdapterError.conflict) { try await f.service.fileCopy(.prepare(plan),device:f.second) }
    }

    @Test func noUnapprovedTransferAndNoOverwrite() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await FileSaveFixture.make(root,grants:["list","read","transfer"])
        let plan = try await f.copyPlan(), workspace = plan.source.workspace
        let target = f.output.appending(path:plan.name)
        await #expect(throws:(any Error).self) { try await f.service.fileCopy(.prepare(plan),device:f.first) }
        let first = try await f.service.fileCopy(.prepare(plan),device:f.second)
        let id = try #require(first.id), proof = try #require(first.review?.approval)
        let cancelled = try await f.service.fileCopy(.cancel(workspace:workspace,id:id),device:f.second)
        #expect(cancelled.status == .cancelled)
        await #expect(throws:(any Error).self) {
            try await f.service.fileCopy(.approve(workspace:workspace,id:id,approval:proof),device:f.second)
        }
        #expect(!FileManager.default.fileExists(atPath:target.path))
        let next = try await f.service.fileCopy(.prepare(plan),device:f.second)
        let secondID = try #require(next.id), nextProof = try #require(next.review?.approval)
        try Data("existing".utf8).write(to:target)
        _ = try await f.service.fileCopy(.approve(workspace:workspace,id:secondID,approval:nextProof),device:f.second)
        #expect(try await f.copyStatus(secondID).status == .conflict)
        #expect(try Data(contentsOf:target) == Data("existing".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath:f.output.path) == [plan.name])
    }

    @Test func metadataAndRevokedSourceDoNotPermitSaving() async throws {
        for transfer in [false,true] {
            let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
            defer { try? FileManager.default.removeItem(at:root) }
            let f = try await FileSaveFixture.make(root,grants:transfer ? ["list","read","transfer"] : ["list","read"])
            let plan = try await f.copyPlan()
            if transfer {
                let first = try await f.service.fileCopy(.prepare(plan),device:f.second)
                let id = try #require(first.id), proof = try #require(first.review?.approval)
                try await f.service.store.update { state in
                    let grant = try #require(state.lookupCopy(id))
                    state.components.pausedAreas = [f.page.area]
                    #expect(throws:(any Error).self) { try grant.check(state,status:.waiting,approver:nil) }
                    _ = try state.migratePausedComponents(registry:ComponentRegistry(workspace:f.service.host.directory))
                    #expect(state.lookupCopy(id) == nil && state.components.pausedAreas == nil)
                    #expect(state.components.fileCopies?[id]?.status == .expired)
                }
                await #expect(throws:(any Error).self) {
                    try await f.service.fileCopy(.approve(workspace:plan.source.workspace,id:id,approval:proof),device:f.second)
                }
                let status = try await f.copyStatus(id)
                #expect(status.status == .expired && status.review == nil)
                await #expect(throws:ComponentAdapterError.denied) { try await f.copyStatus(id,device:f.first) }
            } else {
                await #expect(throws:(any Error).self) { try await f.service.fileCopy(.prepare(plan),device:f.second) }
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath:f.output.path).isEmpty)
        }
    }
}
#endif
