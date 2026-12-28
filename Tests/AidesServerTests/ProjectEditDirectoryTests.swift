import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct ProjectEditDirectoryTests {
    private let fm = FileManager.default

    @Test func directoryVacancyPinsOnlyExistingAncestors() throws {
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appending(component: UUID().uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let device = UUID()
        let grant = ProjectEditGrant(workspace: UUID(), area: UUID(), project: UUID(), grantor: device,
            requester: UUID(), root: try .choose(root, directory: true),
            binding: .init(revision: UUID(), target: device, folder: "project",
                           access: .init(mode: .direct, recursive: true, exclusions: ["skip"])))
        let existing = root.appending(path: "existing")
        try fm.createDirectory(at: existing, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: root.appending(path: "link"), withDestinationURL: existing)
        for bad in ["skip/a", "existing", "EXISTING/a", "../a", "link/b", "existing/check.sh"] {
            #expect(throws: (any Error).self) { try ProjectEditTarget.directoryVacancy(grant: grant, path: bad) }
        }
        try Data("synthetic".utf8).write(to: root.appending(path: "password.txt"))
        #expect(try !ProjectEditTarget.list(grant: grant).contains("password.txt"))
        #expect(throws: (any Error).self) { try ProjectEditTarget.read(grant: grant, path: "password.txt") }
        #expect(throws: (any Error).self) { try ProjectEditTarget.vacant(grant: grant, path: "existing/password.txt") }
        let vacancy = try ProjectEditTarget.directoryVacancy(grant: grant, path: "existing/a/b")
        #expect(vacancy.directoryPaths == ["existing/a", "existing/a/b"])
        try vacancy.validate(grant: grant)
        #expect(try fm.contentsOfDirectory(atPath: existing.path).isEmpty)
        #expect(throws: (any Error).self) { try vacancy.withParent(grant: grant) { _, _ in } }
        try fm.createDirectory(at: existing.appending(path: "a"), withIntermediateDirectories: false)
        #expect(throws: (any Error).self) { try vacancy.validate(grant: grant) }
    }
}

extension ProjectEditDirectoryTests {
    @Test func privateDirectoryStageNeverRemovesUnexpectedChildrenOrReplacements() throws {
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appending(component: UUID().uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let leaf = root.appending(path: "a/b")
        let hidden = leaf.appending(path: ".other")
        let anchor = try ComponentFilePin.choose(root, directory: true)
        try anchor.withParent { fd in
            let staged = try ProjectEditDirectory.stage(["a", "b"], in: fd)
            #expect(staged.identities.count == 2)
            try Data("other".utf8).write(to: hidden)
            #expect(throws: (any Error).self) { try staged.removeEmpty(in: fd, check: {}) }
            #expect(try Data(contentsOf: hidden) == Data("other".utf8))
            try fm.moveItem(at: leaf, to: root.appending(path: "moved"))
            try fm.createDirectory(at: leaf, withIntermediateDirectories: false)
            #expect(throws: (any Error).self) { try staged.removeEmpty(in: fd, check: {}) }
            #expect(fm.fileExists(atPath: leaf.path))
            let other = try ProjectEditDirectory.stage(["x", "y", "z"], in: fd)
            #expect(throws: (any Error).self) {
                try other.removeEmpty(in: fd) { throw CancellationError() }
            }
            try other.validate(in: fd)
            try other.removeEmpty(in: fd, check: {})
            #expect(!fm.fileExists(atPath: root.appending(path: "x").path))
        }
    }
}

extension ProjectEditDirectoryTests {
    @Test func directoryReadOnlyProjectionPreservesReviewedLevels() throws {
        let levels = ["a", "a/b"]
        let summary = ProjectEditFile(id: UUID(), operation: UUID(), order: 1, kind: .create, name: "a/b",
            destination: nil, status: .verified, reason: nil, added: nil, removed: nil, undone: false,
            canUndo: true, canRedo: false, expires: .now, action: .apply, directoryPaths: levels)
        let projected = ProjectEditProjection(file: summary, before: nil, after: nil).readOnly()
        #expect(!projected.file.canUndo)
        #expect(projected.file.directoryPaths == levels)
    }
}

extension ProjectEditDirectoryTests {
    @Test func onlyExplicitSingleFolderRequestsCanAddMissingAncestors() throws {
        for prompt in ["请新建目录 reading/weekly", "Create folder reading/weekly.", "Please make a directory reading/weekly"] {
            let intent = try #require(ProjectEditDirective.requestedDirectory(prompt))
            #expect(intent.directoryPath == "reading/weekly")
            #expect(intent.requiresReview)
            #expect(intent.changes.count == 1)
        }
        for prompt in ["Create weekly/report.md", "How to create folder weekly", "Please make a directory ../b",
                       "请新建目录 a/../b", "请创建目录 a 并创建 b.md", "新建文件 a/b.md", "Create folder a/check.sh"] {
            #expect(ProjectEditDirective.requestedDirectory(prompt) == nil)
        }
    }
}

extension ProjectEditDirectoryTests {
    @Test(arguments: [false, true])
    func approvalAndReversalStayOnTheGrantedDevice(remote: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let target: URL
        let claim: ClaimedReply
        var listener: Task<Int, any Error>?
        if remote {
            let session = try await RemoteProjectEditRunTests.Session(f, mode: .direct,
                                                                       prompt: "Please create folder docs/a/b.")
            claim = session.claim
            target = f.root.appending(path: "remote").appending(path: f.folder.lastPathComponent)
            try fm.createDirectory(at: target, withIntermediateDirectories: true)
            let peer = try await RemoteProjectEditRelayRunTests.Device(f, session, folder: target)
            listener = Task { try await peer.listen() }
        } else {
            let tool = try await ProjectEditToolGatewayTests.Tool(f, prompt: "请新建目录 docs/a/b")
            target = f.folder
            claim = tool.claim
        }
        defer { listener?.cancel() }
        do {
            let docs = target.appending(path: "docs")
            try fm.createDirectory(at: docs, withIntermediateDirectories: false)
            let run = claim.run.id
            let model = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
                                     localModels: f.service.localModels, client: ModelClient())
            let status = await AgentRuntime(claim, gateway: model, notifications: ReplyNotifications(),
                                            registry: .init(workspace: f.service.host.directory), useLoop: true).run()
            try #require(status == .waiting)
            #expect(await store.snapshot().app.metrics.requests == 0)
            let pending = try await store.routedEditResult(run, device: f.owner).summary
            let review = try #require(pending.reviews.first)
            #expect(pending.files.first?.directoryPaths == ["docs/a", "docs/a/b"])
            #expect(try fm.contentsOfDirectory(atPath: docs.path).isEmpty)
            let approval = ProjectEditReviewRequest(revision: pending.revision, id: review.id,
                fingerprint: review.fingerprint, sequence: review.sequence, selected: review.selected)
            let approved = try await store.routedEditResult(run, device: f.peer, command: .decide(approval)).summary
            let row = try #require(approved.files.first)
            try #require(row.status == .verified && row.canUndo)
            #expect(row.directoryPaths == ["docs/a", "docs/a/b"])
            #expect(row.added == nil && row.removed == nil)
            let leaf = docs.appending(path: "a/b")
            #expect(try fm.contentsOfDirectory(atPath: leaf.path).isEmpty)
            if remote { #expect(!fm.fileExists(atPath: f.folder.appending(path: "docs").path)) }
            let undo = ProjectEditReverseRequest(id: UUID(), revision: approved.revision, action: .undo, selected: [row.id])
            let restored = try await store.routedEditResult(run, device: f.owner, command: .reverse(undo)).summary
            try #require(restored.files.first?.canRedo == true)
            #expect(try fm.contentsOfDirectory(atPath: docs.path).isEmpty)
            let redo = ProjectEditReverseRequest(id: UUID(), revision: restored.revision, action: .redo, selected: [row.id])
            let redone = try await store.routedEditResult(run, device: f.peer, command: .reverse(redo)).summary
            try #require(redone.files.first?.canUndo == true)
            let other = leaf.appending(path: "other.md")
            try Data("user".utf8).write(to: other)
            let changed = try await store.routedEditResult(run, device: f.owner).summary
            #expect(changed.files.first?.reason == "conflict")
            let denied = ProjectEditReverseRequest(id: UUID(), revision: changed.revision, action: .undo, selected: [row.id])
            if !remote {
                await #expect(throws: (any Error).self) {
                    try await store.routedEditResult(run, device: f.owner, command: .reverse(denied))
                }
            }
            #expect(try Data(contentsOf: other) == Data("user".utf8))
            try fm.moveItem(at: leaf, to: docs.appending(path: "other"))
            try fm.createDirectory(at: leaf, withIntermediateDirectories: false)
            let changedAgain = try await store.routedEditResult(run, device: f.peer).summary
            #expect(changedAgain.files.first?.canUndo == false)
            #expect(fm.fileExists(atPath: leaf.path))
        } catch {
            listener?.cancel()
            _ = try await listener?.value
            throw error
        }
        if let listener {
            listener.cancel()
            #expect(try await listener.value == 3)
        }
    }

    @Test func directoryReviewCannotAuthorizeAFileOrSurviveRevocation() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let tool = try await ProjectEditToolGatewayTests.Tool(f, prompt: "Create folder docs")
        await #expect(throws: (any Error).self) { try await tool.execute([tool.edit("docs", "text", new: true)]) }
        let slot = try ProjectEditTarget.directoryVacancy(grant: tool.grant, path: "docs")
        let command = ProjectToolEdit(input: .init(kind: .create, name: "docs"), source: slot, destination: nil)
        await #expect(throws: ApprovalWait.self) { try await tool.execute([command]) }
        let pending = try await tool.batch()
        var copy = pending
        #expect(throws: (any Error).self) { try copy.authorize(nil, device: pending.requester) }
        let choice = ProjectEditDecision(id: pending.plan.id, fingerprint: pending.plan.fingerprint,
                                         sequence: 1, selected: pending.plan.items.map(\.id))
        try await f.service.store.update { state in
            try state.setProjectEditAccess(project: f.project.id, device: f.owner, target: f.owner,
                                           previous: tool.grant.binding.revision, root: nil,
                                           access: .init(mode: .readOnly, recursive: true),
                                           workspace: f.service.host.directory)
            state.revise()
        }
        await #expect(throws: (any Error).self) { try await tool.batch(choice) }
        #expect(!fm.fileExists(atPath: f.folder.appending(path: "docs").path))
    }
}

extension ProjectEditDirectoryTests {
    @Test func interruptedPrivateStageRequiresOwnershipAndNoActiveDispatchForCleanup() throws {
        let workspace = fm.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        let project = workspace.appending(path: "project")
        try fm.createDirectory(at: project, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: workspace) }
        let root = try ComponentFilePin.choose(project, directory: true)
        let vault = ProjectEditRecovery(directory: workspace, workspace: UUID())
        let item = UUID(), start = Date.now
        let folder = try vault.reserve(operation: UUID(), item: item, root: root, bytes: 0, now: start)
        let names = [item.uuidString + ".dirs", "b"]
        let staged = try folder.withParent(recovery: true) { try ProjectEditDirectory.stage(names, in: $0) }
        try vault.stageDirectory(item: item, staged: staged)
        let late = start.addingTimeInterval(86_401)
        try vault.purgeExpired(now: late, holding: [item])
        try folder.withParent(recovery: true) { try staged.validate(in: $0) }
        let extra = folder.root.appending(path: names[0] + "/b/other")
        try Data("protected".utf8).write(to: extra)
        try vault.purgeExpired(now: late, holding: [])
        #expect(try Data(contentsOf: extra) == Data("protected".utf8))
        try fm.removeItem(at: extra)
        try vault.purgeExpired(now: late, holding: [])
        #expect(!fm.fileExists(atPath: folder.root.appending(path: names[0]).path))
    }
}

extension ProjectEditDirectoryTests {
    enum Stop: CaseIterable, Sendable { case beforePlacement, placed, substituted }

    @Test func busyUnapprovedEditCanReplanAfterExplicitReview() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let tool = try await ProjectEditToolGatewayTests.Tool(f, prompt: "Create directory briefs/may")
        let store = f.service.store, id = tool.claim.run.id
        let slot = try ProjectEditTarget.directoryVacancy(grant: tool.grant, path: "briefs/may")
        let command = ProjectToolEdit(input: .init(kind: .create, name: "briefs/may"), source: slot, destination: nil)
        await #expect(throws: ApprovalWait.self) { try await tool.execute([command]) }
        let original = try await tool.batch()
        // The workspace lease might be held by another edit. A busy lease
        // does not prove either an approval or an undecided proposal.
        let note = try await ProjectEditJournal.withHostLease(directory: f.service.host.directory,
            workspace: tool.grant.workspace, create: false) { _ in
            try await f.sendFollowUp(to: tool.claim, mode: .steer, "改为创建 briefs/june", by: f.owner)
        }
        try #require(note?.status == .received)
        #expect(try await store.claimQueuedReply() == nil)
        let refreshed = try await store.routedEditResult(id, device: f.peer).summary
        #expect(refreshed.reviews.isEmpty && refreshed.files.first?.status == .unavailable)
        #expect(try await store.claimQueuedReply()?.run.id == id)
        #expect(try await tool.batch() == original)
        #expect(!fm.fileExists(atPath: f.folder.appending(path: "briefs").path))
    }

    @Test(arguments: Stop.allCases, [false, true])
    func journalRecoveryRequiresAnExactPlacedHierarchy(_ stop: Stop, amended: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let tool = try await ProjectEditToolGatewayTests.Tool(f, prompt: "Create directory reports/day")
        let grant = tool.grant, gateway = tool.gateway, directory = gateway.registry.workspace
        let slot = try ProjectEditTarget.directoryVacancy(grant: grant, path: "reports/day")
        let command = ProjectToolEdit(input: .init(kind: .create, name: "reports/day"), source: slot, destination: nil)
        await #expect(throws: ApprovalWait.self) { try await tool.execute([command]) }
        let waiting = try await f.sendFollowUp(to: tool.claim, mode: .steer, "到哪一步了？")
        #expect(waiting.answer?.contains("等待批准") == true)
        let leaf = f.folder.appending(path: "reports/day")
        try ProjectEditJournal.access(directory: directory, workspace: grant.workspace, create: false) { journal in
            var batch = try #require(try journal.batches().first)
            try batch.authorize(.init(id: batch.plan.id, fingerprint: batch.plan.fingerprint,
                                      sequence: 1, selected: batch.plan.items.map(\.id)), device: f.owner)
            try journal.saveBatch(&batch)
        }
        let approved = try await f.sendFollowUp(to: tool.claim, mode: .steer, "What is the status?")
        #expect(approved.answer?.contains("approved") == true)
        #expect(approved.answer?.contains("File changes") == true)
        #expect(!fm.fileExists(atPath: leaf.path))
        try ProjectEditJournal.access(directory: directory, workspace: grant.workspace, create: false) { journal in
            var batch = try #require(try journal.batches().first)
            let witness = try ProjectEditWitness(batch: batch, index: 0, workspace: directory)
            let dispatch = try witness.prepare(operation: batch.plan.id, order: journal.nextEditOrder())
            batch.setStatus(0, .dispatched, receipt: dispatch)
            try journal.saveBatch(&batch)
            if stop == .beforePlacement { return }
            try witness.commitDirectories(dispatch, until: ContinuousClock.now + .seconds(10), validate: {})
            if stop == .substituted {
                try fm.moveItem(at: leaf, to: f.folder.appending(path: "preserved"))
                try fm.createDirectory(at: leaf, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
        }
        // The write may already be visible. A status question must not settle
        // the in-flight receipt, resume the run or ask for a second approval.
        let dispatched = try await tool.batch()
        let zh = try await f.sendFollowUp(to: tool.claim, mode: .steer, "进度如何？", by: f.owner)
        let en = try await f.sendFollowUp(to: tool.claim, mode: .steer, "How far along are we?")
        #expect(zh.answer?.contains("尚未核验") == true && zh.answer?.contains("文件改动") == true)
        #expect(en.answer?.contains("not yet verified") == true && en.answer?.contains("File changes") == true)
        #expect(en.answer?.contains("reports/day") == false && zh.answer?.contains("等待批准") == false)
        #expect(try await tool.batch() == dispatched)
        let state = await f.service.store.snapshot()
        #expect(state.runs.last?.status == .waiting)
        #expect(state.context.requests[tool.claim.run.id]?.steering.sequence == 0)
        if amended {
            // Simulate a second client changing scope before anyone opens
            // File changes. Neither that change nor its retry is a receipt.
            let store = f.service.store, run = tool.claim.run.id
            let queued = try await f.sendFollowUp(to: tool.claim, mode: .queue, "What files did you change?")
            _ = try await f.sendFollowUp(to: tool.claim, mode: .steer, "Do not make any more changes.", by: f.owner)
            let held = await store.snapshot()
            try #require(held.runs.first { $0.id == run }?.status == .waiting)
            #expect(held.context.requests[run]?.editWaitID == dispatched.plan.id)
            #expect(held.runs.first { $0.id == queued.queuedTaskID }?.status == .queued)
            #expect(try await store.claimQueuedReply() == nil)
            #expect(try await tool.batch() == dispatched)
            let result = try await store.routedEditResult(run, device: f.peer).summary
            let expected: ProjectEditStatus = switch stop {
            case .beforePlacement: .failed
            case .placed: .verified
            case .substituted: .unknown
            }
            #expect(result.files.first?.status == expected)
            let reviewed = await store.snapshot()
            #expect(reviewed.runs.first { $0.id == run }?.status == (stop == .substituted ? .waiting : .queued))
            #expect(fm.fileExists(atPath: leaf.path) == (stop != .beforePlacement))
            return
        }
        try ProjectEditJournal.access(directory: directory, workspace: grant.workspace, create: false) { journal in
            let records = try gateway.editBatches(project: grant.project, state: state, journal: journal)
            let expected: ProjectEditStatus = switch stop {
            case .beforePlacement: .failed
            case .placed: .verified
            case .substituted: .unknown
            }
            #expect(records.first?.plan.items.first?.status == expected)
            #expect(try gateway.editBatches(project: grant.project, state: state, journal: journal) == records)
            #expect(fm.fileExists(atPath: leaf.path) == (stop != .beforePlacement))
        }
        let reconciled = try await tool.batch()
        let final = try await f.sendFollowUp(to: tool.claim, mode: .steer, "现在进度怎么样？")
        let expected = switch stop {
        case .beforePlacement: "失败"
        case .placed: "已核验"
        case .substituted: "无法确认"
        }
        #expect(final.answer?.contains(expected) == true && final.answer?.contains("文件改动") == true)
        #expect(try await tool.batch() == reconciled)
    }
}

extension ProjectEditDirectoryTests {
    @Test func blockedPathCannotBecomeAnAuthorizedDirectoryOrMoveDestination() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        _ = try await ProjectEditToolGatewayTests.Tool(f, prompt: "Create directory reports")
        for prompt in ["Create directory password.txt/weekly", "Move weekly.txt to password.txt"] {
            let input = NewMessage(text: prompt, modelID: f.model.id, approveCloud: false,
                cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
                toolkitMailAccountID: nil, requestID: UUID())
            _ = try await ChatProjection.$projectEditEnabled.withValue(true) {
                try await f.service.message(in: f.chat.id, input: input, deviceID: f.peer)
            }
            let state = await f.service.store.snapshot()
            let run = try #require(state.runs.last { $0.submissionID == input.requestID })
            let pin = try #require(state.context.requests[run.id])
            #expect(pin.editIntent == nil && pin.editBlock == .scope)
        }
    }
}

extension ProjectEditDirectoryTests {
    @Test func projectFolderAndGenericDeviceActionCannotBothClaimARequest() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let tool = try await ProjectEditToolGatewayTests.Tool(f, prompt: "请新建文件夹 docs")
        let state = await f.service.store.snapshot()
        let pin = try #require(state.context.requests[tool.claim.run.id])
        #expect(pin.deviceTurn?.target == f.owner)
        #expect(pin.deviceTurn?.action == nil)
        #expect(pin.editIntent?.directoryPath == "docs")
        func resolve(enabled: Bool, selected: UUID?) throws -> DeviceTurn {
            try ChatProjection.$projectEditEnabled.withValue(enabled) {
                try Policy().resolveTurn(pin, text: "Create folder docs", selected: selected, cloud: false, in: state)
            }
        }
        let conflict = try resolve(enabled: true, selected: f.peer)
        #expect(conflict.clarify && conflict.target == nil && conflict.action == nil)
        let legacy = try resolve(enabled: false, selected: f.peer)
        #expect(!legacy.clarify && legacy.target == f.peer && legacy.action == .folder)
    }
}
