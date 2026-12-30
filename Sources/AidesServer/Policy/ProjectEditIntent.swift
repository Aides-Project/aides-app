import AidesCore
import Foundation
import Vapor

enum ProjectEditBlock: String, Codable, Sendable {
    case authorization, target, followup, scope, localModel

    func message(chinese: Bool) -> String {
        switch self {
        case .authorization:
            chinese ? "没有修改文件。请在项目的文件夹设置中核对编辑权限，再发送请求。" :
                "No files changed. Check edit access in the project’s folder settings, then send a new request."
        case .target:
            chinese ? "没有修改文件。请核对项目文件夹所在的设备及连接。" :
                "No files changed. Check the device that holds the project folder and its connection."
        case .followup:
            chinese ? "没有修改文件。请重新说明要修改的文件、版本和具体改动。" :
                "No files changed. Specify the file, its version and the intended change."
        case .scope:
            chinese ? "没有修改文件。请核对项目的授权目录、排除项和允许的操作。" :
                "No files changed. Check the authorized folder, exclusions and permitted actions."
        case .localModel:
            chinese ? "没有修改文件。请使用本地模型处理项目文件内容。" :
                "No files changed. Use a local model to work with project file contents."
        }
    }
}

/// A private ceiling for one submitted message. Its digest is committed by
/// the Run independently of a check or report. Never constructed by callers.
struct ProjectEditIntent: Codable, Equatable, Sendable {
    let version: String
    // Older queued requests lack proof of the review/undo UI negotiation.
    // Decode their history as before, but do not resume their edit tools.
    private let turnVersion: String?
    let workspace, area, project, chat, task, origin: UUID
    let revision, target, device, submission: UUID
    // Nil for host-held folders, including pre-remote requests.
    private let remoteHost: UUID?
    let setting: ApprovalSetting?
    // Old queued messages may have frozen a newer policy that the sender
    // never saw. Only an unversioned chat can safely match missing proof.
    private let observedApproval: UUID?
    private let submitDigest, grantDigest: String
    private let directive: ProjectEditDirective

    /// A follow-up message cannot replace the sealed directory.
    func reviewingDirectory(_ updates: SteeringSnapshot) throws -> Self {
        guard directoryPath == nil || updates.entries.isEmpty else { throw SteeringChanged() }
        return self
    }

    var directoryPath: String? { directive.directoryPath }
    var paths: [String] { directive.paths }
    func matchesDirectory(path: String, levels: [String]?) -> Bool {
        guard let directoryPath else { return levels == nil }
        guard directoryPath.utf8.elementsEqual(path.utf8), let levels, !levels.isEmpty,
              let parsed = try? ProjectRelativePath(path), levels.count <= parsed.components.count else { return false }
        for (offset, level) in levels.reversed().enumerated() {
            let expected = parsed.components.dropLast(offset).joined(separator: "/")
            guard level.utf8.elementsEqual(expected.utf8) else { return false }
        }
        return true
    }

    var needsDiscovery: Bool { !directive.discovery.isEmpty }
    var requiresReview: Bool {
        directive.requiresReview || directive.changes.count + directive.discovery.count > ProjectEditBudget.directItems
    }
    func includes(_ path: String) -> Bool { directive.includes(path) }
    func covers(_ paths: [String]) -> Bool { directive.covers(paths) }
    func allows(_ kind: ProjectEditKind, path: String, destination: String? = nil) -> Bool {
        directive.allows(kind, path: path, destination: destination)
    }

    /// A separate save action can authorize exactly one vacant Markdown
    /// leaf. It cannot request discovery, overwrite, or submit model text.
    init(save: WeeklyReportProjectRequest, grant: ProjectEditGrant, chat: Chat,
         task: UUID, device: UUID, host: UUID?) throws {
        guard save.valid, save.report.workspaceID == grant.workspace, save.report.areaID == grant.area,
              save.project == grant.project, save.target == grant.grantor, save.binding == grant.binding.revision,
              chat.id == save.report.chatID, chat.areaID == grant.area, chat.projectID == grant.project,
              chat.archivedAt == nil, grant.binding.access.allows(.create, path: save.name),
              ProjectEditRiskPolicy.target(save.name) != .blocked else { throw ProjectIO.changed }
        version = ProjectEditProtocol.version
        turnVersion = ChatPresentationProtocol.turnVersion
        workspace = grant.workspace
        area = grant.area
        project = grant.project
        self.chat = chat.id
        self.task = task
        origin = ChatSubmission.messageID(device: device, chat: chat.id, request: save.id)
        revision = grant.binding.revision
        target = grant.grantor
        remoteHost = grant.remoteSelection == nil ? nil : host
        self.device = device
        submission = save.id
        setting = chat.approval
        observedApproval = nil // Separately authenticated save, never a queued message.
        submitDigest = try TaskBasis.fingerprint(save)
        grantDigest = try TaskBasis.fingerprint(grant)
        directive = .init(changes: [.init(kind: .create, name: save.name)])
    }

    func checkSource(_ request: ContextRequest, run: Run) throws {
        guard version == ProjectEditProtocol.version, request.basis != nil, request.editBlock == nil,
              request.scope.workspaceID == workspace, request.scope.areaID == area, request.scope.projectID == project,
              request.scope.chatID == chat, request.taskID == task, request.origin == origin, request.deviceID == device,
              run.handoffID == nil, run.handoffDigest == nil, request.handoffDigest == nil, request.sensitiveReply == nil,
              run.submissionID == submission, run.submissionDigest == submitDigest,
              origin == ChatSubmission.messageID(device: device, chat: chat, request: submission),
              let turn = request.deviceTurn, !turn.clarify, turn.target == nil || turn.target == target,
              turn.host == (remoteHost ?? target), turn.origin == device, request.selection?.canvasRevision == nil,
              !run.approvedCloud || (request.selection?.lookup == true && !needsDiscovery && !directive.followsProposal &&
                                     directive.changes.allSatisfy { $0.kind == .create || $0.kind == .modify })
        else { throw ProjectIO.changed }
    }

    /// Call under the same store transaction as each tool action, in addition
    /// to the claim/decision check. Only a live attempt or its own suspended
    /// review can use this authority. History and cancellations cannot.
    func validate(request: ContextRequest, run: Run, state: ServerState, workspace directory: URL) throws -> ProjectEditGrant {
        try Task.checkCancellation()
        guard ChatProjection.available, turnVersion == ChatPresentationProtocol.turnVersion,
              observedApproval == setting?.version,
              let current = state.runs.first(where: { $0.id == task }),
              current.status == .running || (current.status == .waiting && current.error == "projectEditApproval"),
              run.id == current.id, run.editSeal == current.editSeal, run.inputDigest == current.inputDigest,
              let stored = state.context.requests[task], stored.editIntent == self, request.editIntent == self,
              request.attemptID != nil, stored.attemptID == request.attemptID, stored.needsNewApproval != true,
              let model = state.app.models.first(where: { $0.id == stored.modelID }),
              let conversation = state.app.chats.first(where: { $0.id == chat }), conversation.approval == setting,
              state.context.forgotten[origin] == nil,
              ProcessInfo.processInfo.environment["AIDES_DISABLE_AGENT_LOOP"] != "1" else { throw ProjectIO.changed }
        try run.checkAuthority(request)
        try state.validateRequest(current, model: model)
        _ = try current.acceptedInput(in: conversation, request: stored)
        // Older proposal chains did not bind the preview by identity.
        guard !directive.followsProposal else { throw ProjectIO.changed }
        let grant = try Policy().editGrant(project: project, device: device, state: state,
                                           workspace: directory, revision: revision)
        guard grant.grantor == target, grant.area == area, grant.workspace == workspace,
              remoteHost == (grant.remoteSelection == nil ? nil : state.devices?.host),
              try TaskBasis.fingerprint(grant) == grantDigest else { throw ProjectIO.changed }
        return grant
    }
}
