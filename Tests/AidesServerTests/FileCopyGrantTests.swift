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

    @Test func migrationRetiresBothCopyEndpointsWithoutRetryingDispatchedWrites() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await FileSaveFixture.make(root, grants:["list","read","transfer"])
        let plan = try await f.copyPlan()
        let reply = try await f.service.fileCopy(.prepare(plan), device:f.second)
        let id = try #require(reply.id)
        let registry = ComponentRegistry(workspace:f.service.host.directory)
        var state = await f.service.store.snapshot()
        let grant = try #require(state.lookupCopy(id))
        let approval = try grant.review(for:f.first).approval
        var changedEpochOnly = state
        changedEpochOnly.rotateComponentEpoch(f.page.component, in:f.page.area)
        #expect(throws:(any Error).self) { try grant.scope.source.check(in:changedEpochOnly, device:f.second) }
        #expect(throws:(any Error).self) { try grant.scope.target.check(in:changedEpochOnly, device:f.second) }
        for expected in [FileCopyStatus.expired,.denied,.unknown] {
            if expected == .denied { try state.authorizeCopy(grant,device:f.first,approval:approval) }
            if expected == .unknown { try state.startCopyWrite(grant,approver:f.first) }
            var migrated = state
            migrated.components.memberPauses = [f.page.area:[
                f.page.component:.init(paused:true,epoch:UUID())]]
            try migrated.migratePausedComponents(registry:registry)
            #expect(migrated.components.fileCopies?[id]?.status == expected)
            #expect(migrated.components.fileCopies?[id]?.step == nil)
            #expect(migrated.context.fileLocationTickets.isEmpty && migrated.lookupCopy(id) == nil)
            #expect(migrated.pendingCopies(area:f.page.area, project:nil).isEmpty)
            #expect(throws:(any Error).self) { try migrated.authorizeCopy(grant,device:f.first,approval:approval) }
            #expect(throws:(any Error).self) { try migrated.startCopyWrite(grant,approver:f.first) }
            let repeated = try migrated.migratePausedComponents(registry:registry)
            #expect(!repeated)
            #expect(migrated.components.fileCopies?[id]?.status == expected)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath:f.output.path).isEmpty)
    }

    @Test func accountWithdrawalClearsPendingAndDispatchedProposals() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await FileSaveFixture.make(root,grants:["list","read","transfer"])
        let plan = try await f.copyPlan(name:"private-copy-sentinel.txt")
        let reply = try await f.service.fileCopy(.prepare(plan),device:f.second)
        let id = try #require(reply.id), proof = try #require(reply.review?.approval)
        var state = await f.service.store.snapshot()
        let grant = try #require(state.lookupCopy(id))
        for bytes in try [state.workspaceSnapshot()] + Array(state.workspaceRows().values) {
            let text = String(decoding:bytes,as:UTF8.self)
            #expect(!text.contains(plan.name) && !text.contains(proof) && !text.contains(plan.item))
        }
        let restarted = try await AidesService(host:f.service.host)
        let status = try await restarted.fileCopy(.status(workspace:plan.source.workspace,id:id),device:f.second)
        #expect(status.status == .expired && status.review == nil)
        await #expect(throws:(any Error).self) {
            try await restarted.fileCopy(.approve(workspace:plan.source.workspace,id:id,approval:proof),device:f.second)
        }
        for expected in [FileCopyStatus.expired,.denied,.unknown] {
            if expected == .denied { try state.authorizeCopy(grant,device:f.second,approval:proof) }
            if expected == .unknown { try state.startCopyWrite(grant,approver:f.second) }
            var cancelled = state
            // Simulate an account binding without any external credentials.
            let connection = UUID()
            cancelled.components.settings[plan.source.binding] = .object(["connection":.string(connection.uuidString)])
            cancelled.clearConnectionTickets([UUID()])
            #expect(cancelled.lookupCopy(id) != nil)
            let before = try cancelled.accountCleanupImpact([connection],removing:false)
            #expect(before["reviews"] == .int(expected == .expired ? 1 : 0))
            cancelled.clearConnectionTickets([connection])
            let after = try cancelled.accountCleanupImpact([connection],removing:false)
            #expect(after["reviews"] == .int(0) && after["revision"] != before["revision"])
            #expect(cancelled.context.copyApprovals.isEmpty)
            #expect(cancelled.components.fileCopies?[id]?.status == expected)
            #expect(cancelled.components.fileCopies?[id]?.step == nil)
            #expect(throws:(any Error).self) { try cancelled.authorizeCopy(grant,device:f.second,approval:proof) }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath:f.output.path).isEmpty)
    }

    @Test func revocationOnlyRetiresAffectedCopiesAndTickets() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let fixture = try await FileSaveFixture.make(root,grants:["list","read","transfer"])
        let plan = try await fixture.copyPlan()
        let reply = try await fixture.service.fileCopy(.prepare(plan),device:fixture.second)
        let id = try #require(reply.id), proof = try #require(reply.review?.approval)
        let snapshot = await fixture.service.store.snapshot()
        let grant = try #require(snapshot.lookupCopy(id))
        let unrelated = PairedDevice(name:"One")
        var state = snapshot
        state.app.devices.append(unrelated)
        state.revokeResourceChoices(for:unrelated.id)
        state.cancelComponentReviews([UUID()])
        try grant.check(state,status:.waiting,approver:nil)
        #expect(!state.context.fileLocationTickets.isEmpty)
        for endpoint in [plan.source.page, plan.source.binding] {
            var detached = snapshot
            detached.detach([endpoint])
            #expect(detached.context.fileLocationTickets.isEmpty)
            #expect(detached.lookupCopy(id) == nil && detached.components.fileCopies?[id]?.status == .expired)
        }
        var edited = snapshot
        try edited.bind(fixture.page)
        #expect(edited.lookupCopy(id) == nil && edited.context.fileLocationTickets.isEmpty)
        for device in [fixture.first,fixture.second] {
            var revoked = snapshot
            revoked.revokeResourceChoices(for:device)
            #expect(revoked.lookupCopy(id) == nil && revoked.context.fileLocationTickets.isEmpty)
            #expect(revoked.components.fileCopies?[id]?.status == .expired)
        }
        // An independent reviewer can invalidate a dispatch without invalidating the
        // originating device's independent picker or any unrelated read grant.
        try state.authorizeCopy(grant,device:fixture.second,approval:proof)
        var inFlight = snapshot
        inFlight.app.devices.append(unrelated)
        let approval = try grant.review(for:unrelated.id).approval
        try inFlight.authorizeCopy(grant,device:unrelated.id,approval:approval)
        var writing = inFlight
        try writing.startCopyWrite(grant,approver:unrelated.id)
        writing.revokeResourceChoices(for:unrelated.id)
        inFlight.revokeResourceChoices(for:unrelated.id)
        #expect(inFlight.lookupCopy(id) == nil && inFlight.components.fileCopies?[id]?.status == .denied)
        #expect(writing.lookupCopy(id) == nil && writing.components.fileCopies?[id]?.status == .unknown)
        #expect(!writing.context.fileLocationTickets.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath:fixture.output.path).isEmpty)
    }

    @Test func emptyFileCanStayLocalButCannotStartOneDriveUpload() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await FileSaveFixture.make(root,grants:["list","read","transfer"])
        try Data().write(to:f.folder.appending(path:"a.txt"),options:.atomic)
        let plan = try await f.copyPlan()
        let source = try await f.service.resolveFileLocation(plan.source,item:plan.item,device:f.second)
        let host = try await f.service.resolveFileLocation(plan.target,item:nil,device:f.second)
        let state = await f.service.store.snapshot()
        let local = try FileCopyScope(plan:plan,source:source,target:host,origin:f.second,state:state)
        #expect(local.size == 0)
        // At the same preflight boundary change only the resolved destination
        // provider. A size violation must stop before inspection or dispatch.
        let oneDrive = FileLocation(reference:plan.target,provider:.onedrive,name:"OneDrive",
                                    root:"Output",status:.available,actions:[.browse,.create])
        let target = ResolvedFileLocation(location:oneDrive,binding:host.binding,page:host.page,
            settings:host.settings,resource:host.resource,packageKey:host.packageKey,
            areaEpoch:host.areaEpoch,operations:host.operations)
        #expect(throws:ComponentAdapterError.limit) {
            try FileCopyScope(plan:plan,source:source,target:target,origin:f.second,state:state)
        }
        #expect(state.context.copyApprovals.isEmpty)
    }

    @Test func limitsAndPrivateSessions() async throws {
        let queue = FileCopyQueue()
        for _ in 0..<4 { try await queue.begin() }
        await #expect(throws:AppleFailure.busy) { try await queue.begin() }
        for _ in 0..<4 { await queue.finish() }
        for _ in 0..<8 {
            try await queue.begin()
            await queue.finish()
        }
        await #expect(throws:AppleFailure.busy) { try await queue.begin() }
    }
}
#endif
