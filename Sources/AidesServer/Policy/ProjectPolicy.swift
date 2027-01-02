import AidesCore
import Foundation
import Vapor

/// Private upper bound. No host paths or executable bytes. This value is
/// immutable even when the current attempt changes or a device reconnects.
struct ProjectAuthority: Codable, Equatable, Sendable {
    // Part of the immutable operation seal. A pending v1 run must never
    // acquire the recovery terms of a newly submitted request.
    static let rules = 2
    let version: Int
    let project: UUID
    let area: UUID
    let grant: String
    let setting: ApprovalSetting?
    let intent: ProjectIntent
    let operations: [PlannedOperation]
    let reviewer: UUID?

    var mode: ApprovalMode { setting?.mode ?? .ask }

    func validateFormat() throws {
        guard version == 1 || version == Self.rules, intent.policy == setting?.version,
              operations.map(\.action) == PlannedOperation.actions(for: intent),
              Set(operations.map(\.id)).count == operations.count,
              intent.report.map({ intent.runCheck && Self.validName($0) }) ?? true else { throw CheckpointError() }
    }

    /// Count every start and dispatched envelope. Only the original
    /// contract treated these counters as a cumulative execution budget.
    func acceptsUsage(attempts: Int, reservedSeconds: Int) -> Bool {
        guard attempts >= 0, reservedSeconds >= 0 else { return false }
        switch version {
        case 1: return attempts <= 6 && reservedSeconds <= 60
        case Self.rules: return true
        default: return false
        }
    }

    static func validName(_ name: String) -> Bool {
        name.utf8.count <= 80 && name.wholeMatch(of: #/[A-Za-z0-9][A-Za-z0-9_-]{0,76}\.md/#) != nil
    }
}

struct PlannedOperation: Codable, Equatable, Sendable {
    let id: UUID
    let action: ProjectAction
    let environment: OperationEnvironment

    static func actions(for intent: ProjectIntent) -> [ProjectAction] {
        var steps: [ProjectAction] = [.inspect]
        if intent.runCheck { steps.append(.validate) }
        if intent.report != nil { steps += [.createReport, .verifyReport] }
        return steps
    }

    func target(in authority: ProjectAuthority) throws -> String {
        switch action {
        case .inspect, .validate: return "check.sh"
        case .createReport, .verifyReport:
            guard let name = authority.intent.report, ProjectAuthority.validName(name) else { throw ProjectIO.changed }
            return name
        }
    }
}

enum OperationLimits {
    static let reviews = OperationReviewRules.callsPerRun
    static let approvalLifetime: TimeInterval = 300
    static let maximumRecordBytes = 16_384
}

enum OperationRule: Equatable {
    case routine, human, localReview, blocked
}

extension Policy {
    func freeze(_ intent: ProjectIntent, chat: Chat, model: ModelProfile,
                in state: ServerState, reviewer: UUID?) throws -> ProjectAuthority {
        guard model.kind.isLocal, let project = chat.projectID, let area = chat.areaID,
              let binding = state.checkFolders?[project], binding.area == area, binding.workspace == state.workspaceID,
              binding.project == project, binding.binding.id == intent.binding, chat.approval?.version == intent.policy,
              state.app.projects.contains(where: { $0.id == project && $0.areaID == area }),
              intent.report == nil || binding.binding.canReport else {
            throw Abort(.forbidden, reason: "Check the project binding and choose a local model.")
        }
        try state.requireArea(area)
        try binding.validateHost(in: state)
        let list = PlannedOperation.actions(for: intent).map { action in
            let environment: OperationEnvironment = action == .validate
                ? (binding.binding.platform == .trustedMac ? .seatbelt : .linuxVM) : .native
            return PlannedOperation(id: UUID(), action: action, environment: environment)
        }
        let ceiling = try ProjectAuthority(version: ProjectAuthority.rules, project: project, area: area,
            grant: TaskBasis.fingerprint(binding), setting: chat.approval, intent: intent, operations: list,
            reviewer: chat.approval?.mode == .delegate ? reviewer : nil)
        do { try ceiling.validateFormat() }
        catch { throw Abort(.badRequest, reason: "Use a new Markdown filename such as report.md.") }
        return ceiling
    }

    /// Refuse a changed binding or policy on the old Run, even after switching
    /// back. A later grant may only be used by a newly submitted request.
    func current(_ pin: ContextRequest, in state: ServerState) throws -> ProjectGrant {
        guard let plan = pin.projectWork, let basis = pin.basis, pin.basisVersion == 2,
              basis.target.provider.isLocal, !basis.approvedCloud,
              plan.mode != .delegate || plan.reviewer == state.operationReviewer?.id,
              pin.scope.workspaceID == state.workspaceID, pin.scope.areaID == plan.area, pin.scope.projectID == plan.project,
              let chat = state.app.chats.first(where: { $0.id == pin.scope.chatID && $0.archivedAt == nil }),
              chat.approval == plan.setting, chat.areaID == plan.area, chat.projectID == plan.project,
              state.app.projects.contains(where: { $0.id == plan.project && $0.areaID == plan.area }),
              let live = state.checkFolders?[plan.project], live.area == plan.area, live.project == plan.project,
              live.workspace == state.workspaceID, live.binding.id == plan.intent.binding,
              try TaskBasis.fingerprint(live) == plan.grant else { throw ProjectIO.changed }
        try plan.validateFormat()
        try state.requireArea(plan.area)
        try state.requirePairedDevice(pin.deviceID)
        try live.validateHost(in: state)
        return live
    }

    func rule(_ op: PlannedOperation, plan: ProjectAuthority, binding: CheckBinding) -> OperationRule {
        guard binding.id == plan.intent.binding, plan.operations.contains(op) else { return .blocked }
        switch op.action {
        case .inspect: return op.environment == .native ? .routine : .blocked
        case .verifyReport:
            return binding.canReport && plan.intent.report != nil && op.environment == .native ? .routine : .blocked
        case .validate:
            switch binding.platform {
            case .untrustedMac: return .blocked
            case .linux: return op.environment == .linuxVM ? .human : .blocked
            case .trustedMac: guard op.environment == .seatbelt else { return .blocked }
            }
        case .createReport:
            guard binding.canReport, plan.intent.report != nil, op.environment == .native else { return .blocked }
        }
        switch plan.mode {
        case .ask: return .human
        case .delegate: return .localReview
        case .full: return .routine
        }
    }
}

extension Policy {
    /// The requester can be any active paired client. The selected execution
    /// host must independently retain the original verified directory.
    func editGrant(project: UUID, device: UUID, state: ServerState, workspace: URL,
                   revision: UUID? = nil) throws -> ProjectEditGrant {
        _ = try page(device, in: state)
        guard let grant = state.editFolders?[project], grant.project == project,
              grant.binding.revision == state.editRevisions?[project],
              revision == nil || revision == grant.binding.revision else { throw ProjectIO.changed }
        try grant.validate(in: state, workspace: workspace)
        return grant
    }

    /// A ceiling on an already admitted request. The runtime must separately
    /// prove its original user intent, live attempt, versions and recoverability.
    func editRule(grant: ProjectEditGrant, setting: ApprovalSetting?, items: [ProjectEditItem],
                  prior: [ProjectEditItem] = [], risk: ProjectEditRisk) throws -> OperationRule {
        let access = grant.binding.access
        try access.validate()
        guard grant.binding.version == ProjectEditBinding.currentVersion,
              grant.binding.target == grant.grantor, risk != .blocked,
              items.allSatisfy({ access.allows($0.kind, path: $0.name, destination: $0.destination) })
        else { return .blocked }
        let size = ProjectEditBudget.classify(items, prior: prior)
        guard size != .blocked else { return .blocked }
        // ProjectAuthority.mode includes a legacy default of .ask. Only an
        // explicit review setting can tighten a user's separate direct grant.
        let explicitReview = setting?.mode == .ask && setting?.followsProjectAccess != true
        guard access.mode == .direct, !explicitReview, risk == .ordinary, size == .ordinary,
              items.allSatisfy({ $0.kind == .create || $0.kind == .modify }) else { return .human }
        return .routine
    }
}
