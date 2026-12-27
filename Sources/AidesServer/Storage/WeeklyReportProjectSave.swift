import AidesCore
import Foundation

/// A user-initiated, one-file operation. There is no inherited model, cloud
/// approval, tool session, or queue entry. Only the source is historical.
struct WeeklyReportProjectSave: Codable, Equatable, Sendable {
    let request: WeeklyReportProjectRequest
    let intent: ProjectEditIntent
    let sourceAttempt: UUID
    let attempt: UUID
    let chinese: Bool

    var turn: ChatTurnIdentity {
        .init(workspaceID: intent.workspace, areaID: intent.area, projectID: intent.project,
              chatID: intent.chat, originMessageID: intent.origin, taskID: intent.task, attemptID: attempt)
    }

    func check(_ run: Run) throws {
        guard request.valid, run.id == intent.task, run.inputMessageID == intent.origin, run.chatID == intent.chat,
              run.id != request.report.messageID, run.authority == .historic, run.modelID == nil, !run.approvedCloud,
              run.operationSeal == nil, run.handoffID == nil, run.handoffDigest == nil, run.status != .queued,
              run.submissionID == request.id, run.submissionDigest == (try TaskBasis.fingerprint(request)),
              run.editSeal == (try TaskBasis.fingerprint(self)), attempt != sourceAttempt,
              intent.origin == ChatSubmission.messageID(device: intent.device, chat: intent.chat, request: request.id)
        else { throw ProjectIO.changed }
    }
}

extension WeeklyReportProjectRequest {
    /// Both original and revised reports have to match a fresh rendering.
    /// Neither Markdown nor a blob path is accepted from the client.
    func read(in state: ServerState, device: UUID, directory: URL) throws
        -> (text: String, attempt: UUID, chinese: Bool) {
        try Task.checkCancellation()
        let record = try state.requireArtifact(report, deviceID: device)
        let source = report.messageID
        guard valid, record.format == .markdown, record.sha256 == digest, record.projectID == project,
              record.byteCount <= ProjectEditBudget.hardFileBytes,
              let run = state.runs.first(where: { $0.id == source && $0.chatID == report.chatID }),
              run.status == .completed, run.handoffID == nil,
              let pin = state.context.requests[source], state.context.forgotten[pin.origin] == nil,
              pin.scope.projectID == project else { throw ArtifactFileError.unavailable }
        let files = ArtifactFiles(directory: directory)
        let inputs = try record.reportReceipt == nil
            ? WeeklyReportInputs(original: report, digest: digest, state: state, device: device)
            : state.requireWeeklyReport(report, record: record, deviceID: device)
        let data = try inputs.render(files: files)
        guard try data == files.read(record), let text = String(data: data, encoding: .utf8),
              text.utf8.elementsEqual(data), ProjectEditRiskPolicy.content(text) != .blocked,
              inputs.deadline.map({ $0 > .now }) ?? true,
              state.artifactDeadline(record).map({ $0 > .now }) ?? true else { throw ArtifactFileError.unavailable }
        return (text, inputs.receipt.attempt, inputs.chinese)
    }
}

extension OperationGateway {
    /// Reauthenticate the active native action at every gateway boundary,
    /// including a later review on a different member device.
    func reportScope(_ claim: ClaimedReply, state: ServerState, status: WorkStatus) throws -> ProjectEditToolPlan {
        let run = state.runs[try claim.index(in: state, status: status)]
        guard let save = run.weeklySave, claim.run.weeklySave == save, claim.run.editSeal == run.editSeal,
              save.attempt == claim.owner.attemptID, ChatProjection.available,
              status == .running || (status == .waiting && run.error == "projectEditApproval"),
              state.context.requests[run.id] == nil, state.context.mail[run.id] == nil,
              state.context.forgotten[run.inputMessageID] == nil,
              let chat = state.app.chats.first(where: { $0.id == run.chatID })
        else { throw ProjectIO.changed }
        _ = try run.acceptedInput(in: chat, request: nil)
        let grant = try policy.editGrant(project: save.request.project, device: save.intent.device, state: state,
                                         workspace: registry.workspace, revision: save.request.binding)
        let intent = try ProjectEditIntent(save: save.request, grant: grant, chat: chat, task: run.id,
                                           device: save.intent.device, host: state.devices?.host)
        guard intent == save.intent, try save.request.read(in: state, device: intent.device,
            directory: registry.workspace).attempt == save.sourceAttempt else { throw ProjectIO.changed }
        return .init(grant: grant, intent: intent, run: run)
    }
}
