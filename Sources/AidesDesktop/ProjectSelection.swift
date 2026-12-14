import AidesCore
import Foundation

/// Captured when the user adds a project check to ONE message. Never infer an
/// operation from text, the approval mode, or the presence of a project.
struct ProjectSelection: Equatable, Identifiable {
    var id: UUID { binding.id }
    let modelID: UUID
    let projectID: UUID
    let areaID: UUID
    let binding: CheckBinding
    let mode: ApprovalMode
    var policy: UUID?
    var runCheck: Bool
    var report: String?

    static func validName(_ name: String) -> Bool {
        name.utf8.count <= 80 && name.wholeMatch(of: #/[A-Za-z0-9][A-Za-z0-9_-]{0,76}\.md/#) != nil
    }

    func isCurrent(chat: Chat, project: Project?, model: ModelProfile?, approval: ApprovalMode) -> Bool {
        chat.archivedAt == nil && chat.projectID == projectID && chat.areaID == areaID &&
        project?.id == projectID && project?.areaID == areaID && project?.checkBinding == binding &&
        model?.id == modelID && model?.kind.isLocal == true && model?.canRun == true &&
        approval == mode && chat.approval?.version == policy
    }

    func intent(chat: Chat, project: Project?, model: ModelProfile?) throws -> ProjectIntent {
        guard isCurrent(chat: chat, project: project, model: model, approval: chat.approval?.mode ?? .ask),
              !runCheck || binding.platform != .untrustedMac,
              report.map({ runCheck && binding.canReport && Self.validName($0) }) ?? true else {
            throw ServerError.response(status: 409, message: L10n.text("Review the project check and select it again."))
        }
        return ProjectIntent(binding: binding.id, policy: policy, runCheck: runCheck, report: report)
    }
}

extension Workspace {
    func project(for chat: Chat) -> Project? {
        guard let area = chat.areaID else { return nil }
        return state.projects.first { $0.id == chat.projectID && $0.areaID == area }
    }

    func approvalMode(for chat: Chat) -> ApprovalMode {
        draftApprovals[chat.id] ?? state.chats.first(where: { $0.id == chat.id })?.approval?.mode ?? chat.approval?.mode ?? .ask
    }

    func canUse(_ check: ProjectSelection, for chat: Chat, model: ModelProfile?) -> Bool {
        let live = state.chats.first { $0.id == chat.id } ?? chat
        return check.isCurrent(chat: live, project: project(for: live), model: model, approval: approvalMode(for: live))
    }

    var executionDevice: String {
        isLocalMode ? L10n.text("Runs on this Mac") : L10n.text("Runs on the remote Mac at \(address)")
    }
}
