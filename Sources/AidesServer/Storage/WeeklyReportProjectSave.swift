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

extension WeeklyReportProjectSave {
    func verify(_ commands: [ProjectToolEdit]?, step: Int) throws {
        guard step == 0, let commands, commands.count == 1, let command = commands.first,
              command.input.kind == .create, command.input.name.utf8.elementsEqual(request.name.utf8),
              !command.input.model, command.input.destination == nil, command.destination == nil,
              command.source.vacant, let text = command.input.text,
              ArtifactFormat.digest(Data(text.utf8)) == request.digest else { throw ProjectIO.changed }
    }

    func verify(_ items: [ProjectEditItem]) throws {
        guard items.count == 1, let item = items.first, item.kind == .create,
              item.name.utf8.elementsEqual(request.name.utf8), item.destination == nil,
              item.directoryPaths == nil, item.afterDigest == request.digest, item.beforeDigest == nil,
              item.after.map({ ArtifactFormat.digest(Data($0.utf8)) == request.digest }) ?? true
        else { throw ProjectIO.changed }
    }

    func claim(_ run: Run) -> ClaimedReply {
        .init(owner: .init(workspaceID: intent.workspace, taskID: intent.task, attemptID: attempt),
              run: run, reviewModelID: nil)
    }
}

extension ServerState {
    /// Reviewed saves terminate here, never in the model queue. The chat
    /// text describes the initial receipt. Reversals have their own journal.
    mutating func finishWeeklySave(_ id: UUID, status: ProjectEditStatus) throws {
        guard let index = runs.firstIndex(where: { $0.id == id }), let save = runs[index].weeklySave,
              runs[index].status == .running ||
                (runs[index].status == .waiting && runs[index].error == "projectEditApproval"),
              let chat = app.chats.firstIndex(where: { $0.id == save.intent.chat }),
              !app.chats[chat].messages.contains(where: { $0.id == id }) else { throw ProjectIO.changed }
        let origin = try runs[index].acceptedInput(in: app.chats[chat], request: nil)
        let text: String
        switch status {
        case .verified:
            text = save.chinese ? "周报已保存到项目，写入内容已核验。" : "The report was saved to the project and verified."
        case .denied:
            text = save.chinese ? "已拒绝保存周报。" : "Saving the report was declined."
        default:
            text = save.chinese ? "未能核实周报已保存，请查看文件结果。" :
                "The report save could not be verified. Check the file result."
        }
        app.chats[chat].messages.insert(Message(text, role: .assistant, id: id), at: origin.index + 1)
        runs[index].weeklyWriteVerified = status == .verified
        transitionRun(at: index, to: .completed)
        runs[index].updatedAt = .now
        runs[index].error = nil
        revise()
    }
}
