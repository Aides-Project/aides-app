import AidesCore
import Foundation

private struct WeeklySaveAdmission: Sendable {
    let run: UUID
    let execution: Execution?

    struct Execution: Sendable {
        let claim: ClaimedReply
        let grant: ProjectEditGrant
        let intent: ProjectEditIntent
        let text: String
        let hostTarget: ProjectEditTarget?
    }
}

private extension ServerState {
    mutating func admitWeeklySave(_ request: WeeklyReportProjectRequest, device: UUID,
                                  token: String, workspace: URL) throws -> WeeklySaveAdmission {
        guard tokenOwners[token] == device, request.valid, ChatProjection.available,
              let index = app.chats.firstIndex(where: { $0.id == request.report.chatID && $0.archivedAt == nil })
        else { throw ArtifactFileError.unavailable }
        let grant = try Policy().editGrant(project: request.project, device: device, state: self,
                                           workspace: workspace, revision: request.binding)
        let intent = try ProjectEditIntent(save: request, grant: grant, chat: app.chats[index],
                                           task: UUID(), device: device, host: devices?.host)
        let data = try request.read(in: self, device: device, directory: workspace)
        if let prior = runs.first(where: { $0.inputMessageID == intent.origin }) {
            // Never redispatch, even after undo or an unknown outcome.
            guard let save = prior.weeklySave, save.request == request, save.sourceAttempt == data.attempt,
                  prior.submissionDigest == (try TaskBasis.fingerprint(request)) else { throw ProjectIO.changed }
            try prior.checkAuthority(context.requests[prior.id])
            return .init(run: prior.id, execution: nil)
        }
        guard !app.chats[index].messages.contains(where: { $0.id == intent.origin }),
              !runs.contains(where: { $0.status == .running }) else { throw ProjectIO.changed }
        let target = try grant.remoteSelection == nil ? ProjectEditTarget.vacant(grant: grant, path: request.name) : nil
        let save = WeeklyReportProjectSave(request: request, intent: intent, sourceAttempt: data.attempt,
                                           attempt: UUID(), chinese: data.chinese)
        let version = request.report.reference.revision
        let text = data.chinese ? "将阅读周报第 \(version) 版存为新的项目文件。" :
            "Save version \(version) of the reading report as a new project file."
        let message = Message(text, role: .user, id: intent.origin)
        var run = Run(chatID: intent.chat, input: message, modelID: nil, id: intent.task)
        run.status = .running
        run.weeklySave = save
        run.submissionID = request.id
        run.submissionDigest = try TaskBasis.fingerprint(request)
        run.editSeal = try TaskBasis.fingerprint(save)
        try run.checkAuthority(nil)
        app.chats[index].messages.append(message)
        runs.append(run)
        // No queue event. Invalidate the old chat snapshot for peers.
        revise()
        return .init(run: run.id, execution: .init(claim: save.claim(run), grant: grant,
                                                   intent: intent, text: data.text, hostTarget: target))
    }
}

extension AidesService {
    func saveWeeklyReport(_ request: WeeklyReportProjectRequest, device: UUID,
                          credentialHash: String) async throws -> ProjectEditResults {
        let directory = host.directory
        let gateway = OperationGateway(registry: .init(workspace: directory))
        let admission = try await store.update { state in
            try state.admitWeeklySave(request, device: device, token: credentialHash, workspace: directory)
        }
        if let action = admission.execution {
            let claim = action.claim
            do {
                let target: ProjectToolTarget
                if let local = action.hostTarget {
                    target = .host(local)
                } else {
                    let tool = RemoteProjectTool(gateway: gateway, store: store, claim: claim, model: nil,
                                                 grant: action.grant, intent: action.intent)
                    target = try await tool.read(request.name, vacant: true, reference: "report").target
                }
                let operation = try ProjectToolEdit.operation(run: admission.run)
                let item = try OperationGateway.operationID(TaskBasis.fingerprint([operation.uuidString, request.name]))
                let input = ProjectEditInput(id: item, kind: .create, name: request.name, text: action.text)
                let command = ProjectToolEdit(input: input, offered: target, destination: nil)
                guard let plan = try await gateway.runProjectEdits(claim: claim, model: nil, store: store,
                    operation: operation, commands: [command]), let status = plan.items.first?.status
                else { throw ProjectIO.uncertain }
                try await store.update { state in
                    _ = try claim.index(in: state)
                    try state.finishWeeklySave(admission.run, status: status)
                }
            } catch is ApprovalWait {
                // The ordinary project review route finishes this same task.
            } catch {
                try? await store.update { state in
                    try state.stopReply(claim, status: .failed, reason: "reportSave")
                }
                throw error
            }
        }
        let result = try await store.routedEditResult(admission.run, device: device).summary
        guard result.run == admission.run, result.target == request.target, result.binding == request.binding,
              result.chat == request.report.chatID, result.project == request.project,
              result.area == request.report.areaID else { throw ProjectIO.changed }
        return result
    }
}
