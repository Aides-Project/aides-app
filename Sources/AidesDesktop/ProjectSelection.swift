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

/// Checks still default to asking. A project chat can separately inherit the
/// folder's edit grant until the user explicitly chooses to review edits.
enum ChatApprovalChoice: Hashable {
    case project
    case mode(ApprovalMode)

    var needsConfirmation: Bool { self == .project || self == .mode(.full) }

    var checkMode: ApprovalMode {
        switch self {
        case .project: .ask
        case .mode(let value): value
        }
    }

    static func options(for chat: Chat) -> [Self] {
        let modes = ApprovalMode.allCases.map(Self.mode)
        return chat.projectID == nil ? modes : [.project] + modes
    }
}

extension TurnSelection {
    var excludesProjectCheck: Bool { limitedToMessage || selectedOnly == true || subagents == true || stagesHostTools }
}

extension Workspace {
    /// A project check and composer attachments live outside TurnSelection.
    /// Check both against the live draft, including changes from another window.
    func selectedMaterialIssue(_ selection: TurnSelection?, in draft: UUID, attached: Bool) -> String? {
        if hasChange(in: draft), !canUseMessageOnly(in: draft, attached: attached) {
            return ccText("Remove attachments, device targets and project checks to request a change.",
                          "请求跨领域更改前，请移除附件、设备目标和项目检查。")
        }
        if selection?.stagesHostTools == true, !canUseMessageOnly(in: draft, attached: attached) || draftApprovals[draft] != nil {
            return ChatAgentToolReview.incompatible
        }
        if selection?.subagents == true, !canUseMessageOnly(in: draft, attached: attached) {
            return ccText("Remove attachments, device targets and project checks or turn off subtasks.",
                          "请移除附件、设备目标和项目检查，或关闭子任务。")
        }
        guard let selection, selection.selectedOnly == true else { return nil }
        if projectSelections[draft] != nil {
            return L10n.text("Clear the project check or turn off “Use only selected material”.")
        }
        guard selection.hasSelectedMaterial(attachments: attached) else {
            return L10n.text("Add a document or attachment, or turn off “Use only selected material”.")
        }
        return selection.compatibleWithSelectedOnly ? nil :
            L10n.text("Review the selected material separately from other sources and actions.")
    }

    func project(for chat: Chat) -> Project? {
        guard let area = chat.areaID else { return nil }
        return state.projects.first { $0.id == chat.projectID && $0.areaID == area }
    }

    func approvalChoice(for chat: Chat) -> ChatApprovalChoice {
        // A draft can already have a server-side chat while its first
        // submission is being prepared. Keep its pending choice until saved.
        if let mode = draftApprovals[chat.id] { return .mode(mode) }
        let live = state.chats.first { $0.id == chat.id } ?? chat
        if live.projectID != nil, live.approval == nil || live.approval?.followsProjectAccess == true {
            return .project
        }
        return .mode(live.approval?.mode ?? .ask)
    }

    func approvalMode(for chat: Chat) -> ApprovalMode {
        approvalChoice(for: chat).checkMode
    }

    func canUse(_ check: ProjectSelection, for chat: Chat, model: ModelProfile?) -> Bool {
        let live = state.chats.first { $0.id == chat.id } ?? chat
        return check.isCurrent(chat: live, project: project(for: live), model: model, approval: approvalMode(for: live))
    }

    var executionDevice: String {
        L10n.text("The target is chosen per action. Review the device and folder before approving.")
    }
}
