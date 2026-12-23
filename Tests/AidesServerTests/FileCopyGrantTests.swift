#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension FileSaveFixture {
    func copyPlan(name: String = "result.txt") async throws -> FileCopyPlan {
        let workspace = try #require(await service.store.snapshot().workspaceID)
        let list = try await service.fileLocation(.init(workspace:workspace,area:page.area),device:second)
        let ref = try #require(list.locations.first?.reference)
        let rows = try await service.fileLocation(.init(workspace:workspace,area:page.area,reference:ref,
                                                        action:.browse),device:second)
        let source = try #require(rows.items.first { $0.name == "a.txt" })
        return .init(source:ref,item:source.id,target:ref,name:name)
    }
}

struct FileCopyGrantTests {
    @Test func grantPinnedAcrossSeparateApproverAndDurableSteps() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await FileSaveFixture.make(root,grants:["list","read","transfer"])
        let plan = try await f.copyPlan()
        let from = try await f.service.resolveFileLocation(plan.source,item:plan.item,device:f.second)
        let to = try await f.service.resolveFileLocation(plan.target,item:nil,device:f.second)
        var state = await f.service.store.snapshot()
        let scope = try FileCopyScope(plan:plan,source:from,target:to,origin:f.second,state:state)
        let grant = try FileCopyGrant(scope:scope,version:"folderVersion")
        let firstReview = try grant.review(for:f.first), secondReview = try grant.review(for:f.second)
        #expect(firstReview.destination == "output" && firstReview.original == "a.txt")
        #expect(firstReview.approval != secondReview.approval)
        try state.registerCopy(grant)
        #expect(throws:(any Error).self) {
            try state.authorizeCopy(grant,device:f.first,approval:secondReview.approval)
        }
        try state.authorizeCopy(grant,device:f.first,approval:firstReview.approval)
        #expect(throws:(any Error).self) {
            try state.authorizeCopy(grant,device:f.first,approval:firstReview.approval)
        }
        try grant.check(state,status:.reading,approver:f.first)
        #expect(state.components.fileCopies?[grant.id]?.interrupted == .timeout)
        try state.startCopyWrite(grant,approver:f.first)
        #expect(throws:(any Error).self) { try grant.check(state,status:.reading,approver:f.first) }
        try grant.check(state,status:.writing,approver:f.first)
        let disk = try JSONEncoder().encode(state.components.fileCopies)
        let restored = try JSONDecoder().decode([UUID:FileCopyReceipt].self,from:disk)
        #expect(restored[grant.id]?.interrupted == .unknown)
        for secret in [plan.name,plan.item,firstReview.approval,firstReview.original,root.path,"folderVersion"] {
            #expect(!String(decoding:disk,as:UTF8.self).contains(secret))
        }
        for change in 0..<7 {
            var altered = state
            switch change {
            case 0: altered.app.devices.removeAll { $0.id == f.first }
            case 1: altered.app.devices.removeAll { $0.id == f.second }
            case 2: altered.components.pausedAreas = [f.page.area]
            case 3: altered.devices?.host = f.second
            case 4: altered.context.fileLocationTickets.revoke([plan.source.binding])
            case 5:
                altered.devices?.host = f.second
                altered.devices?.host = f.first
            default: altered.components.fileCopies?[grant.id]?.step = UUID()
            }
            #expect(throws:(any Error).self) { try grant.check(altered,status:.writing,approver:f.first) }
        }
    }

    @Test func limitsAndPrivateSessions() async throws {
        let queue = FileCopyQueue()
        for _ in 0..<4 { try await queue.begin() }
        await #expect(throws:AppleFailure.busy) { try await queue.begin() }
        for _ in 0..<4 { await queue.finish(nil) }
        for _ in 0..<8 {
            try await queue.begin()
            await queue.finish(nil)
        }
        await #expect(throws:AppleFailure.busy) { try await queue.begin() }
    }
}
#endif
