import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct RemoteProjectEditRunTests {
    struct Session {
        let gateway: OperationGateway
        let grant: ProjectEditGrant
        let claim: ClaimedReply
        let intent: ProjectEditIntent

        init(_ f: OperationFixture, mode: ProjectEditMode = .ask, prompt: String = "Edit daily.md",
             modelID: UUID? = nil, directive: ProjectEditDirective = .files(.modify, ["daily.md"])) async throws {
            try await f.registerResourceHost()
            let workspace = f.service.host.directory
            gateway = OperationGateway(registry: .init(workspace: workspace))
            grant = try await f.service.store.update { state in
                var target = DeviceProfile(f.peer, alias: "Resource", enabled: true)
                target.access = .init(managed: true)
                state.devices?.profiles.removeAll { $0.id == f.peer }
                state.devices?.profiles.append(target)
                try state.setProjectEditAccess(project: f.project.id, device: f.owner, target: f.peer,
                    previous: nil, root: .remoteSelection(UUID()), access: .init(mode: mode, recursive: true),
                    workspace: workspace, selectedLeaf: f.folder.lastPathComponent)
                state.revise()
                return try Policy().editGrant(project: f.project.id, device: f.owner, state: state, workspace: workspace)
            }
            let input = NewMessage(text: prompt, modelID: modelID ?? f.model.id, approveCloud: false, cloudPreferenceRevision: nil,
                                   computerObservation: nil, attachments: nil, toolkitResourceID: nil,
                                   toolkitMailAccountID: nil, requestID: UUID())
            _ = try await ChatProjection.$projectEditEnabled.withValue(true) {
                try await f.service.message(in: f.chat.id, input: input, deviceID: f.owner)
            }
            try await f.restoreSealedEdit(directive)
            claim = try #require(try await f.service.store.claimQueuedReply())
            let state = await f.service.store.snapshot()
            intent = try #require(state.context.requests[claim.run.id]?.editIntent)
        }
    }

    @Test func reviewRequiresTheOriginalRemoteAttemptAndDistinctTarget() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let session = try await Session(f)
        let store = f.service.store, grant = session.grant, run = session.claim.run.id
        let gateway = session.gateway
        let active = await store.snapshot()
        #expect(throws: (any Error).self) { try gateway.validateRemoteReview(run: run, grant: grant, state: active) }
        try await store.update { try $0.stopReply(session.claim, status: .waiting, reason: "projectEditApproval") }
        let waiting = await store.snapshot()
        #expect(try gateway.validateRemoteReview(run: run, grant: grant, state: waiting) == session.intent)
        #expect(session.intent.target == f.peer && session.intent.device == f.owner)
        let target = ProjectToolTarget.remote(try ProjectRelativePath("daily.md"), grant: grant,
                                              seal: LocalImport.digest(Data()), original: "")
        #expect(!target.vacant && target.local == nil)
        try target.validate(grant: grant)
        _ = try await store.update { try $0.cancelReply(run) }
        let cancelled = await store.snapshot()
        #expect(throws: (any Error).self) { try gateway.validateRemoteReview(run: run, grant: grant, state: cancelled) }
    }

    // Projection-level simulation. No claim of an actual disk write.
    @Test func suspendedReviewResumesOnceForTheExactTerminalProjectionOnly() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let session = try await Session(f)
        let store = f.service.store, grant = session.grant, run = session.claim.run.id
        let operation = try ProjectToolEdit.operation(run: run)
        try await store.update { try $0.stopReply(session.claim, status: .waiting, reason: "projectEditApproval") }
        func projection(_ status: ProjectEditStatus, operation id: UUID? = nil, target: UUID? = nil) -> ProjectEditResults {
            let row = ProjectEditFile(id: UUID(), operation: id ?? operation, order: 0, kind: .modify,
                                      name: "daily.md", destination: nil, status: status, reason: nil,
                                      added: nil, removed: nil, undone: false, canUndo: false, canRedo: false,
                                      expires: nil, action: .apply)
            return ProjectEditResults(run: run, chat: f.chat.id, area: grant.area, project: grant.project,
                                      target: target ?? f.peer, binding: grant.binding.revision, revision: 1,
                                      files: [row], reviews: [])
        }
        try await store.resumeRemoteReview(projection(.pending), grant: grant)
        try await store.resumeRemoteReview(projection(.unavailable), grant: grant)
        try await store.resumeRemoteReview(projection(.denied, operation: UUID()), grant: grant)
        await #expect(throws: (any Error).self) {
            try await store.resumeRemoteReview(projection(.denied, target: f.owner), grant: grant)
        }
        #expect(await store.snapshot().runs.last?.status == .waiting)
        let denied = projection(.denied)
        try await store.resumeRemoteReview(denied, grant: grant)
        let next = try #require(try await store.claimQueuedReply())
        try await store.resumeRemoteReview(denied, grant: grant)
        #expect(next.run.id == run && next.owner.attemptID != session.claim.owner.attemptID)
        #expect(await store.snapshot().runs.last?.status == .running)
    }
}

extension RemoteProjectEditRunTests {
    @Test(arguments: [ProjectEditMode.ask, .direct])
    func offerChecksRiskAndExactProjectedBytes(_ mode: ProjectEditMode) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let session = try await Session(f, mode: mode)
        let before = "Day 1\r\nUnrelated change\n"
        let target = ProjectToolTarget.remote(try ProjectRelativePath("daily.md"), grant: session.grant,
                                              seal: LocalImport.digest(Data()), original: before)
        let offer = ProjectToolOffer(nonce: "ED123456", files: [.init(reference: "F1", target: target, original: before)])
        func batch(_ old: String) throws -> RemoteProjectToolBatch {
            let proposal = #"{"offer":"ED123456","edits":[{"op":"modify","ref":"F1","old":"\#(old)","new":"2"}]}"#
            let commands = try offer.commands(from: proposal, run: session.claim.run.id, intent: session.intent,
                                              grant: session.grant, limitedTo: nil)
            return try RemoteProjectToolBatch(commands, grant: session.grant, intent: session.intent)
        }
        let ordinary = try batch("1")
        #expect(ordinary.routine == (mode == .direct))
        #expect(try !batch("Unrelated change").routine)
        let item = try #require(ordinary.items.first)
        #expect(item.after == "Day 2\r\nUnrelated change\n")
        func projected(_ digest: String?) -> ProjectEditItem {
            .init(id: item.id, kind: item.kind, name: item.name, destination: nil, before: nil, after: nil,
                  beforeDigest: item.beforeDigest, afterDigest: digest, beforeBytes: item.beforeBytes,
                  afterBytes: item.afterBytes, status: .pending)
        }
        try ordinary.verify([projected(item.afterDigest)])
        #expect(throws: (any Error).self) { try ordinary.verify([projected(item.beforeDigest)]) }
        #expect(throws: (any Error).self) { try ordinary.verify([item]) }
        #expect(throws: (any Error).self) { try ordinary.verify([]) }
    }
}
