import AidesCore
import AidesExecution
import Foundation
import Testing
import Vapor
@testable import AidesServer

struct QueuedProjectEditTests {
    private let prompt = "请新建目录 reading/weekly"

    private func bind(_ f: OperationFixture, mode: ProjectEditMode = .direct) async throws {
        try await f.registerResourceHost()
        let root = try ComponentFilePin.choose(f.folder, directory: true)
        try await f.service.store.update { state in
            state.checkFolders = nil
            try state.setProjectEditAccess(project: f.project.id, device: f.peer, target: f.owner,
                previous: nil, root: root, access: .init(mode: mode, recursive: true, exclusions: ["reading/private"]),
                workspace: f.service.host.directory)
            state.revise()
        }
    }

    private func queue(_ f: OperationFixture, after parent: ClaimedReply,
                       text: String? = nil) async throws -> ChatFollowUpRequest {
        let state = await f.service.store.snapshot()
        return ChatFollowUpRequest(workspaceID: parent.owner.workspaceID, chatID: parent.chatID,
            taskID: parent.run.id, originMessageID: parent.origin, attemptID: parent.owner.attemptID,
            requestID: UUID(), mode: .queue, text: text ?? prompt,
            expectedRoute: try #require(ChatModelRoute(f.model, in: state.app)), approveCloud: false,
            expectedApproval: state.app.chats.first { $0.id == parent.chatID }?.approval?.version)
    }

    private func submit(_ input: ChatFollowUpRequest, in f: OperationFixture) async throws -> AppState {
        try await ChatProjection.$projectEditEnabled.withValue(true) {
            try await f.service.followUp(in: f.chat.id, input: input, deviceID: f.peer)
        }
    }

    @Test(arguments: [false, true])
    func directAndQueuedDirectoriesRequireAnIndependentReview(queued: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await bind(f)
        let chat = ContinuityConversation(fixture: f)
        let store = f.service.store
        let submission: UUID
        if queued {
            let parent = try await chat.submit("Suggest a title.")
            let request = try await queue(f, after: parent)
            submission = request.requestID
            let accepted = try await submit(request, in: f)
            let retry = try await submit(request, in: f)
            #expect(accepted.revision == retry.revision)
            #expect(accepted.chatFollowUps.map(\.status) == [.queued])
            let waiting = await store.snapshot()
            #expect(waiting.devices?.turns.first?.id == parent.run.id)
            #expect(waiting.context.requests[parent.run.id]?.editIntent == nil)
            try await chat.complete(parent, chat.plan(parent), answer: "Summer")
        } else {
            submission = UUID()
            let input = NewMessage(text: prompt, modelID: f.model.id, approveCloud: false,
                cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                toolkitResourceID: nil, toolkitMailAccountID: nil, requestID: submission)
            _ = try await ChatProjection.$projectEditEnabled.withValue(true) {
                try await f.service.message(in: f.chat.id, input: input, deviceID: f.peer)
            }
        }

        let ordinary = await store.snapshot()
        let child = try #require(ordinary.runs.first { $0.submissionID == submission })
        #expect(ordinary.context.requests[child.id]?.editIntent == nil && child.editSeal == nil)
        // The rest exercises a persisted approval, not a grant from the prompt.
        try await f.restoreSealedEdit(.directory("reading/weekly"), task: child.id)
        let claim = try #require(try await store.claimQueuedReply())
        let state = await store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        #expect(claim.run.submissionID == submission && claim.run.editSeal != nil)
        #expect(pin.deviceID == f.peer && pin.deviceTurn?.id == claim.run.id)
        #expect(state.devices?.turns.first?.id == claim.run.id)
        #expect(pin.deviceTurn?.action == nil && pin.deviceTurn?.clarify == false)
        #expect(pin.editIntent?.target == f.owner && pin.editIntent?.device == f.peer)
        #expect(pin.editIntent?.revision == state.editFolders?[f.project.id]?.binding.revision)
        #expect(pin.editIntent?.requiresReview == true && pin.editIntent?.directoryPath == "reading/weekly")

        let gateway = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
                                   localModels: f.service.localModels, client: ModelClient())
        let status = await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                        registry: chat.registry, useLoop: true).run()
        let result = await store.snapshot()
        #expect(!FileManager.default.fileExists(atPath: f.folder.appending(path: "reading").path))
        #expect(result.app.metrics.requests == state.app.metrics.requests)
        try #require(status == .waiting && result.runs.last?.error == "projectEditApproval")
        let pending = try await store.routedEditResult(claim.run.id, device: f.owner).summary
        #expect(pending.files.first?.directoryPaths == ["reading", "reading/weekly"])
        let review = try #require(pending.reviews.first)
        let approval = ProjectEditReviewRequest(revision: pending.revision, id: review.id,
            fingerprint: review.fingerprint, sequence: review.sequence, selected: review.selected)
        let approved = try await store.routedEditResult(claim.run.id, device: f.peer, command: .decide(approval)).summary
        #expect(approved.files.first?.status == .verified)
        #expect(FileManager.default.fileExists(atPath: f.folder.appending(path: "reading/weekly").path))
    }

    @Test func readOnlyQueueDoesNotOfferOrTriggerADeviceWrite() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await bind(f, mode: .readOnly)
        let parent = try await ContinuityConversation(fixture: f).submit("Write a poem.")
        let command = try await queue(f, after: parent, text: "Create folder reading/weekly.")
        let accepted = try await submit(command, in: f)
        let child = try #require(accepted.chatFollowUps.first?.queuedTaskID)
        let state = await f.service.store.snapshot()
        let request = try #require(state.context.requests[child])
        #expect(request.editBlock == nil && request.editIntent == nil)
        #expect(request.deviceTurn?.action == nil && request.deviceTurn?.target == nil)
        #expect(accepted.tasks.first { $0.id == child }?.projectEditAccessNeeded != true)
        #expect(!FileManager.default.fileExists(atPath: f.folder.appending(path: "reading").path))
    }

    @Test func queueCannotSilentlyAdoptAnUnseenApprovalPolicy() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await bind(f)
        let parent = try await ContinuityConversation(fixture: f).submit("Suggest a title.")
        let request = try await queue(f, after: parent)
        _ = try await f.service.setApproval(f.chat.id, change: .init(mode: .full, previous: nil, confirmed: true),
                                            device: f.owner)
        let previous = try await submit(request, in: f)
        let staleID = try #require(previous.chatFollowUps.first?.queuedTaskID)
        let state = await f.service.store.snapshot()
        #expect(state.context.requests[staleID]?.editIntent == nil)
        #expect(state.runs.last?.editSeal == nil)
        _ = try await f.service.cancelTask(staleID, deviceID: f.owner)

        let fresh = try await queue(f, after: parent)
        let wire = try AppJSON.encoder().encode(fresh)
        let accepted = try await submit(AppJSON.decoder().decode(ChatFollowUpRequest.self, from: wire), in: f)
        let child = try #require(accepted.chatFollowUps.last?.queuedTaskID)
        let version = try #require(fresh.expectedApproval)
        let queued = await f.service.store.snapshot()
        #expect(queued.context.requests[child]?.editIntent == nil)
        try await f.restoreSealedEdit(.directory("reading/weekly"), task: child)
        let pending = await f.service.store.snapshot()
        let intent = try #require(pending.context.requests[child]?.editIntent)
        #expect(intent.setting?.version == version && intent.requiresReview)
        try await f.service.store.update { current in
            try current.setProjectEditAccess(project: f.project.id, device: f.owner, target: f.owner,
                previous: intent.revision, root: nil, access: nil, workspace: f.service.host.directory)
            current.revise()
        }
        _ = try await f.service.cancelTask(parent.run.id, deviceID: f.owner)
        if let claim = try await f.service.store.claimQueuedReply() {
            let revoked = await f.service.store.snapshot()
            let pin = try #require(revoked.context.requests[claim.run.id])
            #expect(throws: (any Error).self) {
                try intent.validate(request: pin, run: claim.run, state: revoked, workspace: f.service.host.directory)
            }
        }
        #expect(!FileManager.default.fileExists(atPath: f.folder.appending(path: "reading").path))
    }

    @Test func queueWithoutEditSupportCannotRouteProjectEditsToADevice() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await bind(f)
        let parent = try await ContinuityConversation(fixture: f).submit("Suggest a title.")
        let request = try await queue(f, after: parent, text: "Create folder reading/weekly.")
        let accepted = try await f.service.followUp(in: f.chat.id, input: request, deviceID: f.peer)
        let child = try #require(accepted.chatFollowUps.first?.queuedTaskID)
        let state = await f.service.store.snapshot()
        let pin = try #require(state.context.requests[child])
        #expect(pin.editIntent == nil && pin.editBlock == nil && pin.deviceTurn?.action == nil)
        #expect(state.runs.last?.editSeal == nil)
        #expect(!FileManager.default.fileExists(atPath: f.folder.appending(path: "reading").path))
    }

    @Test(arguments: ["改为创建 reading/monthly", "Create folder reading/monthly instead.",
                      "改为创建 reading/private", "改为创建 outside/monthly", "改为只读。不要创建目录。",
                      "The note says “Create folder reading/monthly instead.”"])
    func steeringCannotChooseANewDirectoryOrReuseAnOldApproval(_ change: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await bind(f)
        let chat = ContinuityConversation(fixture: f)
        let store = f.service.store
        let parent = try await chat.submit("Suggest a title.")
        let queued = try await submit(queue(f, after: parent), in: f)
        let id = try #require(queued.chatFollowUps.first?.queuedTaskID)
        try await chat.complete(parent, chat.plan(parent), answer: "Summer")
        try await f.restoreSealedEdit(.directory("reading/weekly"), task: id)
        let gateway = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
                                   localModels: f.service.localModels, client: ModelClient())
        func advance(review: Bool = true) async throws -> ClaimedReply {
            let claim = try #require(try await store.claimQueuedReply())
            try #require(claim.run.id == id)
            let status = await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                            registry: chat.registry, useLoop: true).run()
            let result = await store.snapshot()
            if review {
                try #require(status == .waiting && result.runs.last?.error == "projectEditApproval")
            } else {
                #expect(result.runs.last?.error != "projectEditApproval")
                #expect(try await store.routedEditResult(id, device: f.owner).summary.reviews.isEmpty)
            }
            return claim
        }
        func approval(_ path: String) async throws -> ProjectEditReviewRequest {
            let pending = try await store.routedEditResult(id, device: f.owner).summary
            try #require(pending.reviews.count == 1)
            let review = try #require(pending.reviews.first)
            let row = try #require(pending.files.first { review.selected.contains($0.id) })
            try #require(row.directoryPaths == ["reading", "reading/" + path])
            return .init(revision: pending.revision, id: review.id,
                         fingerprint: review.fingerprint, sequence: review.sequence, selected: review.selected)
        }
        let first = try await advance()
        let stale = try await approval("weekly")
        let progress = try await f.service.taskProgress(id, after: 0, deviceID: f.peer)
        #expect(progress.summary?.phase == .waiting)
        #expect(try await approval("weekly").fingerprint == stale.fingerprint)
        let note = try await ChatProjection.$projectEditEnabled.withValue(true) {
            try await f.sendFollowUp(to: first, mode: .steer, change, by: f.owner)
        }
        #expect(note.taskID == id)
        await #expect(throws: (any Error).self) {
            try await store.routedEditResult(id, device: f.peer, command: .decide(stale))
        }
        let root = f.folder.appending(path: "reading")
        #expect(!FileManager.default.fileExists(atPath: root.path))
        _ = try await advance(review: false)
        #expect(!FileManager.default.fileExists(atPath: root.path))
        #expect(!FileManager.default.fileExists(atPath: f.folder.appending(path: "outside").path))
        let reopened = try await AidesService(host: f.service.host)
        let restored = try await reopened.store.routedEditResult(id, device: f.owner).summary
        #expect(restored.reviews.isEmpty)
        #expect(restored.files.allSatisfy { $0.status != .verified })
        await #expect(throws: (any Error).self) {
            try await reopened.store.routedEditResult(id, device: f.peer, command: .decide(stale))
        }
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }
}
