import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct ProjectEditAdmissionTests {
    private func bind(_ f: OperationFixture, mode: ProjectEditMode = .direct) async throws {
        try await f.registerResourceHost()
        let root = try ComponentFilePin.choose(f.folder, directory: true)
        try await f.service.store.update { state in
            try state.setProjectEditAccess(project: f.project.id, device: f.owner, target: f.owner,
                previous: nil, root: root, access: .init(mode: mode, recursive: true, exclusions: ["private"]),
                workspace: f.service.host.directory)
            state.revise()
        }
    }

    private func send(_ text: String, _ f: OperationFixture, device: UUID? = nil, supported: Bool = true,
                      submission: UUID? = UUID(), target: UUID? = nil) async throws -> ContextRequest {
        let input = NewMessage(text: text, modelID: f.model.id, approveCloud: false, cloudPreferenceRevision: nil,
                               computerObservation: nil, attachments: nil, toolkitResourceID: nil,
                               toolkitMailAccountID: nil, targetDevice: target, requestID: submission)
        _ = try await ChatProjection.$projectEditEnabled.withValue(supported) {
            try await f.service.message(in: f.chat.id, input: input, deviceID: device ?? f.peer)
        }
        let state = await f.service.store.snapshot()
        let run = try #require(state.runs.last { $0.submissionID == submission })
        return try #require(state.context.requests[run.id])
    }

    @Test func retryNeverTurnsLegacyOrUnauthorizedMessagesIntoEdits() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let text = "Please edit docs/A.md."
        let missing = try await send(text, f)
        #expect(missing.editIntent == nil && missing.editBlock == .authorization)
        try await bind(f)
        let old = UUID()
        let legacy = try await send(text, f, supported: false, submission: old)
        let retry = try await send(text, f, submission: old)
        #expect(legacy.taskID == retry.taskID && retry.editIntent == nil)
        let withoutKey = try await send(text, f, submission: nil)
        #expect(withoutKey.editIntent == nil)
        let snapshot = await f.service.store.snapshot()
        #expect(snapshot.context.requests[missing.taskID]?.editIntent == nil)
        #expect(snapshot.runs.count == 3)
        let summaries = snapshot.runs.map { $0.summary() }
        let data = try AppJSON.encoder().encode(summaries)
        let display = try AppJSON.decoder().decode([RunSummary].self, from: data)
        #expect(display.filter { $0.projectEditAccessNeeded == true }.map(\.id) == [missing.taskID])
        for question in ["建议文件修改：修改 A.md", "Explain how to edit A.md.", "先不要修改 A.md", "刚才改了什么"] {
            let pin = try await send(question, f)
            #expect(pin.editIntent == nil && pin.editBlock == nil)
        }
        let outside = try await send("Update private/A.md", f)
        #expect(outside.editIntent == nil && outside.editBlock == .scope)
        let wrong = try await send(text, f, target: f.peer)
        #expect(wrong.editIntent == nil && wrong.editBlock == .target)
    }

    @Test func pairedEditBindsSourceAttemptAndGrantThroughReload() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await bind(f)
        let workspace = f.service.host.directory
        let submitted = try await send("只修改 docs/A.md，B.md 只读", f)
        let claim = try #require(try await f.service.store.claimQueuedReply())
        // PrivateRows deliberately omits request data from the main JSON
        // snapshot. Reopen the actual SQLite store with its context rows.
        let state = try #require(try StateStore<ServerState>.readExisting(directory: workspace))
        let request = try #require(state.context.requests[submitted.taskID])
        let intent = try #require(request.editIntent)
        #expect(intent.device == f.peer && intent.target == f.owner)
        #expect(intent.paths == ["docs/A.md"] && !intent.needsDiscovery && !intent.requiresReview)
        #expect(intent.setting == nil && intent.submission == claim.run.submissionID)
        #expect(intent.covers(["docs/A.md"]) && !intent.includes("B.md"))
        #expect(intent.allows(.modify, path: "docs/A.md"))
        #expect(!intent.allows(.create, path: "docs/A.md"))
        #expect(claim.run.operationSeal == nil && claim.run.editSeal != nil)
        let grant = try intent.validate(request: request, run: claim.run, state: state, workspace: workspace)
        #expect(grant.binding.revision == intent.revision)
        #expect(throws: (any Error).self) {
            try intent.validate(request: submitted, run: claim.run, state: state, workspace: workspace)
        }
        var tampered = request
        tampered.editIntent = nil
        #expect(throws: (any Error).self) { try claim.run.checkAuthority(tampered) }
        var forged = claim.run
        forged.submissionID = UUID()
        #expect(throws: (any Error).self) { try forged.checkAuthority(request) }
        var changed = state
        let index = try claim.index(in: changed)
        changed.runs[index].status = .cancelled
        #expect(throws: (any Error).self) {
            try intent.validate(request: request, run: claim.run, state: changed, workspace: workspace)
        }
        changed = state
        let chatIndex = try #require(changed.app.chats.firstIndex { $0.id == f.chat.id })
        changed.app.chats[chatIndex].approval = ApprovalSetting(.full)
        #expect(throws: (any Error).self) {
            try intent.validate(request: request, run: claim.run, state: changed, workspace: workspace)
        }
        changed = state
        try changed.setProjectEditAccess(project: f.project.id, device: f.owner, target: f.owner,
            previous: intent.revision, root: nil, access: grant.binding.access, workspace: workspace)
        #expect(throws: (any Error).self) {
            try intent.validate(request: request, run: claim.run, state: changed, workspace: workspace)
        }
    }

    @Test func followupRequiresAdjacentUserProposalNotAPathFromTheReply() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await bind(f)
        let preview = try await send("Preview an edit to A.swift.", f, device: f.owner)
        #expect(preview.editIntent == nil)
        let claim = try #require(try await f.service.store.claimQueuedReply())
        let answer = CallResult(id: UUID(), output: .init(text: "Edit B.swift.", inputTokens: 1, outputTokens: 1))
        try await f.service.store.update { state in
            try state.reserveCall(answer.id, for: claim, purpose: .reply, modelID: f.model.id)
            state.context.calls[answer.id]?.dispatchedAt = .now
            try state.completeReply(claim, model: f.model, result: answer, trace: .init())
        }
        let first = try await send("Now apply those changes to the current version of A.swift.", f, device: f.owner)
        let admitted = try #require(first.editIntent)
        #expect(admitted.paths == ["A.swift"])
        let state = await f.service.store.snapshot()
        let context = try admitted.proposalContext(state: state)
        #expect(context == "Preview an edit to A.swift.")
        var changed = state
        changed.context.requests[preview.taskID]?.editPreviewRevision = UUID()
        #expect(throws: (any Error).self) { try admitted.proposalContext(state: changed) }
        let second = try await send("Now apply those changes to the current version of B.swift.", f, device: f.owner)
        #expect(second.editIntent == nil && second.editBlock == .followup)
    }

    @Test func readOnlyDoesNotInheritCheckOrReportAuthority() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await bind(f, mode: .readOnly)
        let request = try await send("Create notes.md", f)
        #expect(request.editIntent == nil && request.editBlock == .authorization)
    }
}
