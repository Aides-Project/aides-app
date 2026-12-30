import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// Reconstruct the persisted shape of an existing, separately sealed tool task.
/// Nothing in the fixture derives a target, operation or consent from the message.
/// The normal claim, gateway, decision and recovery checks still run.
private struct HistoricalProjectEdit: Encodable {
    let version = ProjectEditProtocol.version
    let turnVersion = ChatPresentationProtocol.turnVersion
    let workspace, area, project, chat, task, origin: UUID
    let revision, target, device, submission: UUID
    let remoteHost: UUID?
    let setting: ApprovalSetting?
    let observedApproval: UUID?
    let submitDigest, grantDigest: String
    let directive: ProjectEditDirective
}

extension ServerState {
    mutating func restoreSealedEdit(_ directive: ProjectEditDirective, task: UUID? = nil) throws {
        let index = try #require(runs.lastIndex { $0.status == .queued && (task == nil || $0.id == task) })
        var run = runs[index]
        var pin = try #require(context.requests[run.id])
        try run.checkAuthority(pin)
        let project = try #require(pin.scope.projectID)
        let grant = try #require(editFolders?[project])
        let chat = try #require(app.chats.first { $0.id == run.chatID })
        let model = try #require(app.models.first { $0.id == pin.modelID })
        try #require(run.editSeal == nil && pin.editIntent == nil && pin.editBlock == nil)
        let record = HistoricalProjectEdit(
            workspace: grant.workspace, area: grant.area, project: grant.project, chat: chat.id, task: run.id,
            origin: pin.origin, revision: grant.binding.revision, target: grant.grantor, device: pin.deviceID,
            submission: try #require(run.submissionID), remoteHost: grant.remoteSelection == nil ? nil : pin.deviceTurn?.host,
            setting: chat.approval, observedApproval: chat.approval?.version, submitDigest: try #require(run.submissionDigest),
            grantDigest: try TaskBasis.fingerprint(grant), directive: directive)
        let intent = try AppJSON.decoder().decode(ProjectEditIntent.self, from: AppJSON.encoder().encode(record))
        pin.editIntent = intent
        run.editSeal = try TaskBasis.fingerprint(intent)
        pin.basis = nil
        pin.basisVersion = nil
        try pin.freeze(work: run, model: model, in: self)
        try run.checkAuthority(pin)
        runs[index] = run
        context.requests[run.id] = pin
    }
}

extension OperationFixture {
    func restoreSealedEdit(_ directive: ProjectEditDirective, task: UUID? = nil) async throws {
        try await service.store.update { state in
            try state.restoreSealedEdit(directive, task: task)
        }
    }
}

extension ProjectEditDirective {
    static func files(_ kind: ProjectEditKind, _ names: [String]) -> Self {
        .init(changes: names.map { .init(kind: kind, name: $0) })
    }

    static func directory(_ name: String) -> Self {
        .init(directoryPath: name, changes: [.init(kind: .create, name: name)], requiresReview: true)
    }
}

extension ProjectEditDirective {
    static var readingBaseline: Self {
        let roles: [Role] = [.weekly, .template, .readme, .tests, .chart, .export]
        return .init(discovery: roles.map { .init(role: $0, directory: "reading") })
    }
}

extension OperationFixture {
    /// Restore a completed, receipt-only turn for readback and revocation tests.
    func restoreHistoricalInquiry(_ claim: ClaimedReply) async throws {
        try await service.store.update { state in
            let index = try claim.index(in: state)
            let chat = try #require(state.app.chats.firstIndex { $0.id == claim.chatID })
            let message = try #require(state.app.chats[chat].messages.firstIndex { $0.id == claim.origin })
            let source = state.priorEdit(for: index)
            state.runs[index].editInquiry = .init(source: source)
            state.transitionRun(at: index, to: .completed)
            state.app.chats[chat].messages.insert(Message("Archived receipt", role: .assistant, id: claim.run.id),
                                                   at: message + 1)
            var trace = ContextTrace()
            trace.restricted = true
            trace.completedAtRevision = state.app.revision + 1
            state.context.traces[claim.run.id] = trace
            state.context.replyRevision = state.app.revision + 1
            state.revise()
        }
    }
}

/// Exercise the normal transport, with an actual folder grant and an up-to-date
/// caller. The submitted words can never mint a write capability or a receipt.
func checkOrdinaryProjectRequests(_ prompts: [String]) async throws {
    let f = try await OperationFixture()
    defer { f.cleanup() }
    try await f.registerResourceHost()
    let root = try ComponentFilePin.choose(f.folder, directory: true)
    try await f.service.store.update { state in
        try state.setProjectEditAccess(project: f.project.id, device: f.owner, target: f.owner, previous: nil,
            root: root, access: .init(mode: .direct, recursive: true), workspace: f.service.host.directory)
        state.revise()
    }
    for prompt in prompts {
        let input = NewMessage(text: prompt, modelID: f.model.id, approveCloud: false, cloudPreferenceRevision: nil,
            computerObservation: nil, attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil, requestID: UUID())
        _ = try await ChatProjection.$projectEditEnabled.withValue(true) {
            try await f.service.message(in: f.chat.id, input: input, deviceID: f.peer)
        }
        let state = await f.service.store.snapshot()
        let run = try #require(state.runs.last { $0.submissionID == input.requestID })
        let pin = try #require(state.context.requests[run.id])
        #expect(run.editSeal == nil && run.operationSeal == nil && run.editInquiry == nil)
        #expect(run.projectEditAccessNeeded != true)
        #expect(pin.editIntent == nil && pin.editBlock == nil && pin.projectWork == nil)
        #expect(pin.deviceTurn?.action == nil && pin.deviceTurn?.target == nil)
    }
}
