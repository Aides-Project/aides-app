import AidesCore
import Darwin
import Foundation

struct ProjectEditResult: Codable, Equatable, Sendable {
    let status: ProjectEditStatus
    let pin: ComponentFilePin?
    let recovery: ComponentFilePin?
    let reason: String?

    init(status: ProjectEditStatus, pin: ComponentFilePin? = nil, recovery: ComponentFilePin? = nil,
         reason: String? = nil) {
        self.status = status
        self.pin = pin
        self.recovery = recovery
        self.reason = reason
    }
}

/// Only the private executor journal owns pins, approval and recovery objects.
/// Plan and decision decoders in AidesCore never produce this authority.
struct ProjectEditRecord: Codable, Equatable, Sendable {
    var plan: ProjectEditPlan
    let root: ComponentFilePin
    let pins: [UUID: ComponentFilePin]
    let workspace: UUID
    let area: UUID
    let chat: UUID
    let origin: UUID
    let binding: UUID
    let requester: UUID
    let grant: String
    let policy: UUID?
    var approver: UUID?
    var decision: ProjectEditDecision?
    var results: [UUID: ProjectEditResult] = [:]

    /// Keep a stable digest across disk round trips, including dictionaries
    /// whose UUID keys otherwise encode as unordered alternating arrays.
    func proposalSeal() throws -> String {
        var frozen = plan
        frozen.fingerprint = ""
        frozen.sequence = 1
        for i in frozen.items.indices where frozen.items[i].status != .unavailable {
            frozen.items[i].status = .pending
            frozen.items[i].reason = nil
        }
        return try TaskBasis.fingerprint([
            "project.edits.1", workspace.uuidString, area.uuidString, chat.uuidString, origin.uuidString,
            binding.uuidString, requester.uuidString, grant, policy?.uuidString ?? "",
            TaskBasis.fingerprint(root), TaskBasis.fingerprint(frozen),
            TaskBasis.fingerprint(frozen.items.map { pins[$0.id] })
        ])
    }

    func approvalSeal() throws -> String {
        guard let decision, let approver, decision.sequence == 1, decision.id == plan.id,
              decision.fingerprint == (try proposalSeal()) else { throw ProjectIO.changed }
        return try TaskBasis.fingerprint([TaskBasis.fingerprint(decision), approver.uuidString])
    }

    // A valid legacy seal attests to the exact bytes, not their suitability
    // under today's policy. Retain metadata-only rows for unavailable files.
    fileprivate func validatePreview() throws {
        for item in plan.items {
            if item.status == .unavailable, item.before == nil, item.after == nil { continue }
            try validateContents(item)
        }
    }

    private func validateContents(_ item: ProjectEditItem) throws {
        guard ProjectEditRiskPolicy.target(item.name) != .blocked,
              item.destination.map(ProjectEditRiskPolicy.target) != .blocked,
              item.before.map(ProjectEditRiskPolicy.content) != .blocked,
              item.after.map(ProjectEditRiskPolicy.content) != .blocked else { throw ProjectIO.changed }
    }

    /// Recheck identity, timestamps *and* bytes. A move has two targets in
    /// the same indivisible item. Reject overlapping inputs when staging.
    func recheck(_ item: ProjectEditItem) throws {
        try validateContents(item)
        try root.withParent { fd in
            if item.kind == .create {
                guard pins[item.id] == nil, item.before == nil else { throw ProjectIO.changed }
                try FileSaveDisk.vacant(item.name, in: fd)
            } else {
                guard let pin = pins[item.id], pin.size <= ProjectEditChoice.fileLimit,
                      faccessat(fd, item.name, W_OK, AT_EACCESS | AT_SYMLINK_NOFOLLOW) == 0,
                      try root.child(item.name, at: fd) == pin,
                      let text = item.before, pin.size == item.beforeBytes else { throw ProjectIO.changed }
                let data = try pin.chunk(0..<pin.size)
                guard data == Data(text.utf8), LocalImport.digest(data) == item.beforeDigest else {
                    throw ProjectIO.changed
                }
            }
            if item.kind == .move {
                guard let destination = item.destination else { throw ProjectIO.changed }
                try FileSaveDisk.vacant(destination, in: fd)
            }
            if let after = item.after {
                let data = Data(after.utf8)
                guard data.count == item.afterBytes, data.count <= ProjectEditChoice.fileLimit,
                      LocalImport.digest(data) == item.afterDigest else { throw ProjectIO.changed }
                if plan.undoOf != nil && (item.kind == .modify || item.kind == .create) {
                    guard let saved = results[item.id]?.recovery, saved.size == data.count,
                          try saved.chunk(0..<saved.size, recovery: true) == data else { throw ProjectIO.changed }
                }
            } else if item.kind != .delete { throw ProjectIO.changed }
        }
    }
}

struct ProjectEditScope {
    let scope: OperationScope
    let policy: UUID?
    let grant: ProjectGrant
    let root: ComponentFilePin
    let editBinding: ProjectEditBinding?

    func allows(_ kind: ProjectEditKind, path: String, destination: String?) -> Bool {
        editBinding?.access.allows(kind, path: path, destination: destination) ?? true
    }

    // Keep the old wire seal byte-for-byte when there has never been a
    // separate edit grant. Every explicit change invalidates earlier plans.
    func grantSeal() throws -> String {
        let original = try TaskBasis.fingerprint(grant)
        guard let editBinding else { return original }
        return try TaskBasis.fingerprint([original, editBinding.revision.uuidString])
    }

    func record(_ plan: ProjectEditPlan, requester: UUID, pins: [UUID: ComponentFilePin]) throws -> ProjectEditRecord {
        guard let chat = scope.chat, let origin = scope.origin,
              plan.items.allSatisfy({ allows($0.kind, path: $0.name, destination: $0.destination) })
        else { throw ProjectIO.changed }
        var record = try ProjectEditRecord(plan: plan, root: root, pins: pins, workspace: scope.workspace,
            area: grant.area, chat: chat, origin: origin, binding: grant.binding.id, requester: requester,
            grant: grantSeal(), policy: policy)
        record.plan.fingerprint = try record.proposalSeal()
        return record
    }

    /// Compare ancestors by open directory identity. Case aliases, /var,
    /// Unicode normalization and a relocated workspace must not turn the
    /// workspace's private journals into selectable project files.
    static func outsideWorkspace(_ root: ComponentFilePin, workspace: URL) throws {
        let privateID = try ComponentFilePin.choose(workspace, directory: true).identity
        try root.withParent { fd in
            var current = fcntl(fd, F_DUPFD_CLOEXEC, 0)
            guard current >= 0 else { throw ProjectIO.changed }
            defer { close(current) }
            for _ in 0..<512 {
                let id = try ComponentFilePin.directoryID(current)
                guard id != privateID else { throw ProjectIO.changed }
                let parent = openat(current, "..", O_DIRECTORY | O_NOFOLLOW | O_RDONLY | O_CLOEXEC)
                guard parent >= 0 else { throw ProjectIO.changed }
                close(current)
                current = parent
                if try ComponentFilePin.directoryID(parent) == id { return }
            }
            throw ProjectIO.changed
        }
    }
}

extension Policy {
    func projectEdits(run id: UUID, device: UUID, state: ServerState, workspace: URL,
                      checking record: ProjectEditRecord? = nil) throws -> ProjectEditScope {
        var scope = try page(device, in: state)
        guard let run = state.runs.first(where: { $0.id == id }), run.status == .completed,
              let chat = state.app.chats.first(where: { $0.id == run.chatID && $0.archivedAt == nil }),
              let area = chat.areaID, let project = chat.projectID,
              chat.messages.contains(where: run.matches),
              chat.messages.contains(where: { $0.id == id && $0.role == .assistant && $0.privateReplyExpiry == nil }),
              state.context.mail[id] == nil,
              state.app.projects.contains(where: { $0.id == project && $0.areaID == area }),
              let grant = state.checkFolders?[project], grant.binding.platform == .trustedMac,
              grant.project == project, grant.area == area, grant.workspace == scope.workspace else {
            throw ProjectIO.changed
        }
        try state.requireArea(area)
        try grant.validateHost(in: state)
        let editBinding: ProjectEditBinding?
        if state.editRevisions?[project] != nil || state.editFolders?[project] != nil {
            let live = try editGrant(project: project, device: device, state: state, workspace: workspace)
            guard live.grantor == grant.grantor, live.binding.access.mode != .readOnly,
                  live.root.identity == "\(grant.root.device):\(grant.root.inode):\(grant.root.generation)" else {
                throw ProjectIO.changed
            }
            editBinding = live.binding
        } else {
            editBinding = nil
        }
        try grant.recheck()
        let root = try ComponentFilePin.choose(URL(fileURLWithPath: grant.path, isDirectory: true), directory: true)
        guard root.identity == "\(grant.root.device):\(grant.root.inode):\(grant.root.generation)" else {
            throw ProjectIO.changed
        }
        try ProjectEditScope.outsideWorkspace(root, workspace: workspace)
        scope.area = area
        scope.project = project
        scope.chat = chat.id
        scope.run = id
        scope.origin = run.inputMessageID
        let result = ProjectEditScope(scope: scope, policy: chat.approval?.version, grant: grant,
                                      root: root, editBinding: editBinding)
        if let record {
            guard record.workspace == scope.workspace, record.area == area, record.chat == chat.id,
                  record.origin == run.inputMessageID, record.plan.run == id, record.plan.project == project,
                  record.binding == grant.binding.id, record.plan.device == grant.grantor,
                  record.root == root, record.policy == chat.approval?.version,
                  record.grant == (try result.grantSeal()), record.plan.recoveryExpires > .now,
                  record.plan.items.allSatisfy({ result.allows($0.kind, path: $0.name, destination: $0.destination) })
            else {
                throw ProjectIO.changed
            }
            try state.requirePairedDevice(record.requester)
            if record.decision == nil {
                guard record.plan.sequence == 1, record.approver == nil,
                      record.plan.fingerprint == (try record.proposalSeal()) else { throw ProjectIO.changed }
            } else {
                guard record.plan.sequence == 2, record.plan.fingerprint == (try record.approvalSeal())
                else { throw ProjectIO.changed }
            }
        }
        return result
    }
}

/// Minted only from a live, approved, exact selection. The executor must
/// persist the dispatch first and validate in the store's serial section.
struct ProjectEditPermit: Sendable {
    let record: ProjectEditRecord
    let item: ProjectEditItem
    private let workspace: URL
    private let until: ContinuousClock.Instant

    fileprivate init(record: ProjectEditRecord, item: ProjectEditItem, workspace: URL) {
        self.record = record
        self.item = item
        self.workspace = workspace
        self.until = .now + .seconds(12)
    }

    func validate(in state: ServerState) throws {
        guard (ContinuousClock.now < until), record.plan.expires > .now, let actor = record.approver,
              record.decision?.selected.contains(item.id) == true, item.status == .dispatched else {
            throw ProjectIO.changed
        }
        _ = try Policy().projectEdits(run: record.plan.run, device: actor, state: state, workspace: workspace,
                                     checking: record)
        try record.recheck(item)
    }
}

extension OperationGateway {
    func reviewEdits(_ record: ProjectEditRecord, device: UUID, state: ServerState) throws -> ProjectEditPlan {
        let scope = try policy.projectEdits(run: record.plan.run, device: device, state: state,
                                            workspace: registry.workspace, checking: record)
        try record.validatePreview()
        return try observed("project.edits.review", scope: scope.scope, target: record.plan.device,
                            key: record.plan.fingerprint) { record.plan }
    }

    func decideEdits(_ decision: ProjectEditDecision, record: inout ProjectEditRecord,
                     device: UUID, state: ServerState) throws {
        let scope = try policy.projectEdits(run: record.plan.run, device: device, state: state,
                                            workspace: registry.workspace, checking: record)
        try record.validatePreview()
        let selected = Set(decision.selected)
        guard record.decision == nil, record.plan.id == decision.id, record.plan.expires > .now,
              record.plan.sequence == decision.sequence, record.plan.fingerprint == decision.fingerprint,
              selected.count == decision.selected.count,
              selected.isSubset(of: Set(record.plan.items.filter { $0.status == .pending }.map(\.id)))
        else { throw ProjectIO.changed }
        var exact = record
        for index in exact.plan.items.indices where exact.plan.items[index].status == .pending {
            let item = exact.plan.items[index]
            if selected.contains(item.id) { try record.recheck(item) }
            else { exact.plan.items[index].status = .denied }
        }
        exact.approver = device
        exact.decision = decision
        exact.plan.sequence += 1
        exact.plan.fingerprint = try exact.approvalSeal()
        record = exact
        self.record(.init(scope: scope.scope, id: exact.plan.id, action: "project.edits.decision",
                          fingerprint: exact.plan.fingerprint, outcome: selected.isEmpty ? .denied : .allowed,
                          target: exact.plan.device))
    }

    func dispatchEdit(_ id: UUID, record: inout ProjectEditRecord, state: ServerState) throws -> ProjectEditPermit {
        guard let actor = record.approver, record.plan.expires > .now,
              record.decision?.selected.contains(id) == true,
              let i = record.plan.items.firstIndex(where: { $0.status == .pending }),
              record.plan.items[i].id == id, record.plan.items.allSatisfy({
                  [.pending, .verified, .denied, .unavailable].contains($0.status)
              }) else { throw ProjectIO.changed }
        let scope = try policy.projectEdits(run: record.plan.run, device: actor, state: state,
                                            workspace: registry.workspace, checking: record)
        try record.recheck(record.plan.items[i])
        record.plan.items[i].status = .dispatched
        self.record(.init(scope: scope.scope, id: record.plan.id, action: "project.edits.dispatch",
                          fingerprint: record.plan.fingerprint, outcome: .allowed, target: record.plan.device))
        return ProjectEditPermit(record: record, item: record.plan.items[i], workspace: registry.workspace)
    }

    func finishEdit(_ id: UUID, result: ProjectEditResult, record: inout ProjectEditRecord) throws {
        guard record.decision?.selected.contains(id) == true,
              let index = record.plan.items.firstIndex(where: { $0.id == id }),
              record.plan.items[index].status == .dispatched ||
                (record.plan.items[index].status == .pending && [.failed, .conflict].contains(result.status)),
              [.verified, .unknown, .conflict, .failed].contains(result.status) else { throw ProjectIO.changed }
        record.results[id] = result
        record.plan.items[index].status = result.status
        record.plan.items[index].reason = result.reason
        if result.status != .verified {
            for i in record.plan.items.indices where record.plan.items[i].status == .pending {
                record.plan.items[i].status = .skipped
            }
        }
    }
}
