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
                let version = try #require(batch.receipts[item.id]?.pin?.version)
                #expect(try ComponentFilePin.choose(url, directory: false).version == version)
            } else {
                #expect([.failed, .conflict, .skipped].contains(item.status))
                #expect(!FileManager.default.fileExists(atPath: url.path))
            }
        }
    }

    @Test func cancellationDuringApprovedWriteDoesNotResumeOrReplay() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let names = (0..<16).map { "chapter\($0).md" }
        let tool = try await ProjectEditToolGatewayTests.Tool(f, prompt: "Create " + names.joined(separator: ", "),
                                                            mode: .ask)
        let commands = try names.map { try tool.edit($0, String(repeating: "x", count: 16_384), new: true) }
        await #expect(throws: ApprovalWait.self) { try await tool.execute(commands) }
        let run = tool.claim.run.id
        let store = f.service.store
        let pending = try await store.editResult(run, device: f.owner).summary
        let review = try #require(pending.reviews.first)
        let decision = ProjectEditReviewRequest(revision: pending.revision, id: review.id,
                                                fingerprint: review.fingerprint, sequence: review.sequence,
                                                selected: review.selected)
        let running = Task {
            try await store.routedEditResult(run, device: f.owner, command: .decide(decision)).summary
        }
        do {
            try await interrupt(tool, names: names, with: .cancel)
        } catch {
            running.cancel()
            _ = await running.result
            throw error
        }
        let summary = try await running.value
        let verified = summary.files.filter { $0.status == .verified }
        try #require((1..<names.count).contains(verified.count))
        #expect(verified.allSatisfy { $0.canUndo })
        #expect(summary.reviews.isEmpty)
        let batch = try await tool.batch()
        #expect(batch.receipts.count == verified.count)
        #expect(batch.plan.items[verified.count].reason == "cancelled")
        let replay = try await store.routedEditResult(run, device: f.owner, command: .decide(decision)).summary
        #expect(replay.revision == summary.revision)
        #expect(try await tool.batch() == batch)
        #expect(await store.snapshot().runs.first { $0.id == run }?.status == .cancelled)
        for file in summary.files {
            let path = f.folder.appending(path: file.name).path
            #expect(FileManager.default.fileExists(atPath: path) == (file.status == .verified))
        }
    }

    @Test func revokedThirdDeviceCannotFinishAnUndoOrReadItsResults() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let third = try await f.service.pair(code: f.service.host.createInvite(), name: "Third")
        let names = (0..<12).map { "chapter\($0).md" }
        let tool = try await ProjectEditToolGatewayTests.Tool(f, prompt: "Create " + names.joined(separator: ", "))
        let commands = try names.map { try tool.edit($0, String(repeating: "x", count: 16_384), new: true) }
        _ = try await tool.execute(commands)
        let run = tool.claim.run.id
        _ = try await f.service.cancelTask(run, deviceID: f.owner)
        let store = f.service.store
        let summary = try await store.editResult(run, device: third.deviceID).summary
        try #require(summary.files.count == names.count)
        let undo = ProjectEditReverseRequest(id: UUID(), revision: summary.revision, action: .undo,
                                             selected: summary.files.map(\.id))
        let session = WorkspaceSession(workspace: tool.grant.workspace, device: third.deviceID,
                                       credential: Host.digest(third.token))
        let running = Task {
            try await WorkspaceSession.$current.withValue(session) {
                try await store.routedEditResult(run, device: third.deviceID, command: .reverse(undo))
            }
        }
        do {
            let deadline = ContinuousClock.now + .seconds(10)
            let paths = names.map { f.folder.appending(path: $0).path }
            while paths.allSatisfy({ FileManager.default.fileExists(atPath: $0) }) && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(1))
            }
            _ = try await f.service.revoke(third.deviceID, deviceID: f.owner)
        } catch {
            running.cancel()
            _ = await running.result
            throw error
        }
        await #expect(throws: (any Error).self) { try await running.value }
        await #expect(throws: (any Error).self) {
            try await store.routedEditResult(run, device: third.deviceID, command: .reverse(undo))
        }
        let restored = try await store.routedEditResult(run, device: f.peer).summary
        let files = restored.files.filter { $0.status == .verified }
        try #require(files.count == names.count)
        #expect((1..<names.count).contains(files.filter(\.undone).count))
        for file in files {
            let url = f.folder.appending(path: file.name)
            #expect(FileManager.default.fileExists(atPath: url.path) == !file.undone)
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
            let stale = WorkspaceSession(workspace: tool.grant.workspace, device: f.owner, credential: "expired")
            await #expect(throws: (any Error).self) {
                try await WorkspaceSession.$current.withValue(stale) {
                    try await f.service.cancelTask(tool.claim.run.id, deviceID: f.owner)
                }
            }
            _ = try await f.service.store.editResult(tool.claim.run.id, device: f.owner)
        }
    }
}

extension ProjectEditBatchInterruptionTests {
    /// The helper process owns the real journal and disk. The in-process
    /// relay lets the service commit cancellation just before permit two.
    @Test func cancelledRemoteClaimCannotObtainTheNextPermit() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let names = ["one.md", "two.md", "three.md"]
        let session = try await RemoteProjectEditRunTests.Session(f, mode: .direct,
                                                                prompt: "Edit one.md, two.md and three.md")
        let run = session.claim.run.id
        let store = f.service.store
        let folder = f.root.appending(path: "other/Project")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let original = Data("Day 1\r\nUntouched\n".utf8)
        for name in names { try original.write(to: folder.appending(path: name)) }
        let target = try await RemoteProjectEditRelayRunTests.Device(f, session, folder: folder)
        let relay = Task {
            let until = ContinuousClock.now + .seconds(15)
            while !Task.isCancelled && ContinuousClock.now < until {
                guard case let .job(job) = try await store.nextDeviceEdit(target.caller) else {
                    try await Task.sleep(for: .milliseconds(5))
                    continue
                }
                let request = RemoteEditDiskRequest(job: job, directory: target.storage, workspace: target.grant.workspace,
                    area: target.grant.area, project: target.grant.project, target: target.caller.device,
                    selection: target.selection, root: target.root, access: target.grant.binding.access)
                let command = try AppJSON.decoder().decode(RemoteDiskCommand.self, from: job.payload)
                if case .apply = command {
                    var permits = 0
                    let data = try await RemoteEditDiskProcess.exchange(request) { id, item, seal in
                        try #require(id == job.id)
                        permits += 1
                        let call = RemoteEditCall.permit(id, item, seal)
                        if permits == 1 {
                            return try #require(try await store.deviceEditCall(call, caller: target.caller))
                        }
                        _ = try await f.service.cancelTask(run, deviceID: f.owner)
                        await #expect(throws: (any Error).self) { try await store.deviceEditCall(call, caller: target.caller) }
                        return .idle
                    }
                    #expect(permits == 2)
                    let result = try AppJSON.decoder().decode(RemoteDiskPlan.self, from: data)
                    return try #require(result.plan)
                }
                let data = try RemoteEditDisk(request).perform()
                _ = try await store.deviceEditCall(.deliver(job.id, data), caller: target.caller)
            }
            throw ProjectIO.unavailable
        }
        do {
            let offer = try await session.gateway.projectToolOffer(claim: session.claim, model: f.model, store: store)
            let edits = (1...3).map { #"{"op":"modify","ref":"F\#($0)","old":"1","new":"2"}"# }
            let proposal = #"{"offer":"\#(offer.nonce)","edits":[\#(edits.joined(separator: ","))]}"#
            let commands = try offer.commands(from: proposal, run: run, intent: session.intent,
                                              grant: session.grant, limitedTo: nil)
            let operation = try ProjectToolEdit.operation(run: run)
            await #expect(throws: (any Error).self) {
                try await session.gateway.runProjectEdits(claim: session.claim, model: f.model, store: store,
                                                          operation: operation, commands: commands)
            }
            let saved = try await relay.value
            #expect(saved.items.map(\.status) == [.verified, .failed, .skipped])
            for item in saved.items {
                let expected = item.status == .verified ? Data("Day 2\r\nUntouched\n".utf8) : original
                #expect(try Data(contentsOf: folder.appending(path: item.name)) == expected)
                #expect(!FileManager.default.fileExists(atPath: f.folder.appending(path: item.name).path))
            }
        } catch {
            relay.cancel()
            _ = await relay.result
            throw error
        }
    }
}
