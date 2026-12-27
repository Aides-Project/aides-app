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
    private var directive: ProjectEditDirective

    /// Keep the stored intent and run seal unchanged. Only a complete, direct
    /// sibling replacement can produce another directory proposal. It cannot
    /// turn into a file edit, choose another parent, or waive human review.
    func reviewingDirectory(_ updates: SteeringSnapshot) throws -> Self {
        guard let original = directoryPath, !updates.entries.isEmpty else { return self }
        guard !updates.readOnly, remoteHost == nil, updates.entries.count < ProjectToolEdit.maxSteps
        else { throw SteeringChanged() }
        let parent = original.lastIndex(of: "/").map { original[...$0] } ?? ""
        var copy = self
        for entry in updates.entries {
            let text = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let pattern = #/(?i)(?:(?:请)?改为(?:创建|新建)(?:目录|文件夹)?\s*|(?:please\s+)?(?:instead\s+)?create\s+(?:the\s+)?(?:directory|folder)\s+)([\p{L}\p{N}_/-]+)(?:\s+instead)?[。.!！]?/#
            guard entry.cloudModel == nil, entry.direct == entry.text, text.utf8.count < 1200,
                  let path = text.wholeMatch(of: pattern)?.output.1,
                  let command = ProjectEditDirective.parse("Create directory " + String(path)),
                  let name = command.directoryPath, name.utf8.elementsEqual(path.utf8),
                  name.utf8.starts(with: parent.utf8), !name.dropFirst(parent.count).contains("/"),
                  command.requiresReview, ProjectEditRiskPolicy.target(name) != .blocked
            else { throw SteeringChanged() }
            copy.directive = command
        }
        return copy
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

    fileprivate init(_ command: ProjectEditDirective, grant: ProjectEditGrant, request: ContextRequest,
                     chat: Chat, submission: UUID, digest: String, observedApproval: UUID?) throws {
        version = ProjectEditProtocol.version
        turnVersion = ChatPresentationProtocol.turnVersion
        workspace = grant.workspace
        area = grant.area
        project = grant.project
        self.chat = chat.id
        task = request.taskID
        origin = request.origin
        revision = grant.binding.revision
        target = grant.grantor
        remoteHost = grant.remoteSelection == nil ? nil : request.deviceTurn?.host
        device = request.deviceID
        self.submission = submission
        setting = chat.approval
        self.observedApproval = observedApproval
        submitDigest = digest
        grantDigest = try TaskBasis.fingerprint(grant)
        directive = command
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
        _ = try proposalContext(state: state)
        let grant = try Policy().editGrant(project: project, device: device, state: state,
                                           workspace: directory, revision: revision)
        guard grant.grantor == target, grant.area == area, grant.workspace == workspace,
              remoteHost == (grant.remoteSelection == nil ? nil : state.devices?.host),
              try TaskBasis.fingerprint(grant) == grantDigest else { throw ProjectIO.changed }
        return grant
    }

    /// Only the previous authenticated preview request can supply context.
    /// Do not send the assistant's generated instructions back to the tool.
    func proposalContext(state: ServerState) throws -> String? {
        guard directive.followsProposal else { return nil }
        guard let conversation = state.app.chats.first(where: { $0.id == chat && $0.archivedAt == nil }),
              let request = state.context.requests[task], request.editIntent == self,
              let proposal = request.projectProposal(directive, in: conversation, state: state, revision: revision)
        else { throw ProjectIO.changed }
        return proposal
    }
}

extension ContextRequest {
    /// Called only for a newly accepted, authenticated user submission. Do not
    /// inspect the project at all for ordinary conversation or preview requests.
    mutating func admitProjectEdit(_ input: NewMessage, message: Message, run: Run, chat: Chat,
                                   state: ServerState, workspace: URL) throws {
        guard ChatProjection.available, ChatProjection.projectEditEnabled,
              ProcessInfo.processInfo.environment["AIDES_DISABLE_AGENT_LOOP"] != "1",
              editIntent == nil, editBlock == nil, basis == nil, run.handoffID == nil, handoffDigest == nil,
              sensitiveReply == nil, selection?.canvasRevision == nil, run.matches(message),
              input.text.trimmingCharacters(in: .whitespacesAndNewlines).utf8.elementsEqual(message.text.utf8),
              let project = scope.projectID, let area = scope.areaID, chat.projectID == project, chat.areaID == area,
              let submission = input.requestID, run.submissionID == submission, let digest = run.submissionDigest,
              origin == ChatSubmission.messageID(device: deviceID, chat: chat.id, request: submission) else { return }
        guard let command = ProjectEditDirective.parse(message.text) else {
            if !run.approvedCloud, let path = ProjectEditDirective.proposalPath(message.text),
               ProjectEditRiskPolicy.target(path) != .blocked,
               let grant = state.editFolders?[project], grant.binding.access.allows(.modify, path: path),
               deviceTurn?.clarify == false, deviceTurn?.target == nil || deviceTurn?.target == grant.grantor {
                editPreviewRevision = grant.binding.revision
            }
            return
        }
        // The optional check already pins the same version in Policy.freeze.
        // A nil version only matches a chat that has never had a policy set.
        // Reject inside admission so no turn or attachments survive a race.
        let observed = input.expectedApproval ?? projectWork?.intent.policy
        guard observed == chat.approval?.version else {
            throw Abort(.conflict, reason: "The original message, model or approval changed. Send a new message.")
        }
        guard !run.approvedCloud || (input.approveCloud == true && selection?.lookup == true &&
              command.discovery.isEmpty && !command.followsProposal && command.changes.allSatisfy({ $0.kind == .create || $0.kind == .modify }))
        else { editBlock = .localModel; return }
        guard let previous = state.editFolders?[project], previous.binding.access.mode != .readOnly else {
            editBlock = .authorization
            return
        }
        if command.followsProposal,
           projectProposal(command, in: chat, state: state, revision: previous.binding.revision) == nil {
            editBlock = .followup
            return
        }
        guard let turn = deviceTurn, !turn.clarify, turn.host != nil,
              turn.host == (previous.remoteSelection == nil ? previous.grantor : state.devices?.host),
              turn.target == nil || turn.target == previous.grantor,
              let grant = try? Policy().editGrant(project: project, device: deviceID, state: state, workspace: workspace),
              grant.workspace == scope.workspaceID, grant.area == area else {
            editBlock = .target
            return
        }
        let access = grant.binding.access
        guard command.directoryPath == nil || access.recursive,
              command.paths.allSatisfy({ ProjectEditRiskPolicy.target($0) != .blocked }),
              command.changes.allSatisfy({ access.allows($0.kind, path: $0.name, destination: $0.destination) }),
              command.discovery.allSatisfy({ access.operations.contains(.modify) &&
                  ($0.directory.isEmpty || (access.recursive && access.includes($0.directory) &&
                      ProjectEditRiskPolicy.target($0.directory) != .blocked)) }) else {
            editBlock = .scope
            return
        }
        editIntent = try ProjectEditIntent(command, grant: grant, request: self, chat: chat,
                                           submission: submission, digest: digest, observedApproval: observed)
    }

    fileprivate func projectProposal(_ command: ProjectEditDirective, in chat: Chat,
                                     state: ServerState, revision: UUID) -> String? {
        guard let index = chat.messages.firstIndex(where: { $0.id == origin }), index >= 2,
              let answer = chat.messages.prefix(index).last, answer.role == .assistant,
              let prior = state.runs.first(where: { $0.id == answer.id && $0.chatID == chat.id }),
              prior.status == .completed, prior.handoffID == nil, !prior.approvedCloud,
              let source = prior.submissionID, prior.submissionDigest != nil,
              prior.inputMessageID == ChatSubmission.messageID(device: deviceID, chat: chat.id, request: source),
              let pin = state.context.requests[prior.id], pin.scope.path == scope.path, pin.deviceID == deviceID,
              pin.scope.workspaceID == scope.workspaceID, pin.sensitiveReply == nil, pin.editIntent == nil,
              pin.editPreviewRevision == revision, pin.selection == nil, pin.projectWork == nil,
              state.context.forgotten[pin.origin] == nil, state.context.traces[prior.id]?.restricted != true,
              let proposal = try? prior.acceptedInput(in: chat, request: pin),
              proposal.index + 2 == index, proposal.message.attachments == nil,
              command.matchesProposal(proposal.message.text) else { return nil }
        return proposal.message.text
    }
}
