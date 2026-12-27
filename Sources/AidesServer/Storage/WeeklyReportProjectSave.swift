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
