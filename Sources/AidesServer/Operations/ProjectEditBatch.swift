import AidesCore
import Foundation

enum ProjectEditAction: String, Codable, Sendable {
    case apply, undo, redo
}

/// Host-private. The staged object and both parent chains are part of the
/// dispatch evidence, even when the host stopped before writing a result.
struct ProjectEditReceipt: Codable, Equatable, Sendable {
    let order: Int
    let storage: ComponentFilePin
    let staged: ComponentFilePin?
    var status: ProjectEditStatus = .dispatched
    var pin: ComponentFilePin?
    var recovery: ComponentFilePin?
    var verifiedAt: Date?
    var expires: Date?
    var directoryIDs: [String]?
}

/// Never decode this from an API request. The immutable proposal, decision
/// and per-item witnesses have different lifetimes. Only the private journal
/// advances revision, under the same workspace lease used by legacy edits.
struct ProjectEditBatch: Codable, Equatable, Sendable {
    private(set) var plan: ProjectEditPlan
    let grant: ProjectEditGrant
    let chat: UUID
    let origin: UUID
    let requester: UUID
    let policy: UUID?
    let intent: String

    /// A remote preparation and dispatch run in separate processes. Bind
    /// both the opaque input set and the local policy outcome to this exact
    /// proposal so a peer cannot elevate a review to automatic execution.
    struct RemoteAdmission: Codable, Equatable, Sendable {
        let selection: UUID
        let intent, inputs: String
        let routine: Bool
    }

    private(set) var remoteAdmission: RemoteAdmission?
    private(set) var steeringStamp: String?

    mutating func bindSteering(_ stamp: String) throws {
        guard revision == 0, action == .apply, remoteAdmission == nil, steeringStamp == nil
        else { throw ProjectIO.changed }
        steeringStamp = stamp
        plan.fingerprint = try proposalSeal()
    }

    mutating func bindRemote(_ admission: RemoteAdmission) throws {
        guard revision == 0, remoteAdmission == nil, action == .apply else { throw ProjectIO.changed }
        remoteAdmission = admission
        plan.fingerprint = try proposalSeal()
    }

    let targets: [UUID: ProjectEditTarget]
    let destinations: [UUID: ProjectEditTarget]
    let action: ProjectEditAction
    let predecessors: [UUID: UUID]
    let incoming: [UUID: ComponentFilePin]
    var revision = 0
    private(set) var receipts = [UUID: ProjectEditReceipt]()
    private(set) var approver: UUID?
    // The legacy wire decoder limits a selection to 16 items. Persist the
    // approved IDs independently so a larger private review remains readable.
    var decision: ProjectEditDecision? {
        guard approver != nil, let selected else { return nil }
        return .init(id: plan.id, fingerprint: plan.fingerprint, sequence: 1, selected: selected)
    }
    private(set) var automatic = false
    private(set) var selected: [UUID]?
    private(set) var expires: Date

    init(plan: ProjectEditPlan, grant: ProjectEditGrant, chat: UUID, origin: UUID,
         requester: UUID, policy: UUID?, intent: String, targets: [UUID: ProjectEditTarget],
         destinations: [UUID: ProjectEditTarget] = [:], action: ProjectEditAction = .apply,
         predecessors: [UUID: UUID] = [:], incoming: [UUID: ComponentFilePin] = [:]) throws {
        self.plan = plan
        self.grant = grant
        self.chat = chat
        self.origin = origin
        self.requester = requester
        self.policy = policy
        self.intent = intent
        self.targets = targets
        self.destinations = destinations
        self.action = action
        self.predecessors = predecessors
        self.incoming = incoming
        // The plan deadline is for review. Never use it to time a recovery.
        self.expires = max(plan.expires, .now.addingTimeInterval(86_400))
        try validateProposal()
        self.plan.fingerprint = try proposalSeal()
        if plan.items.isEmpty { selected = [] }
    }

    private func validateProposal() throws {
        let ids = Set(plan.items.map(\.id))
        let writing = plan.items.filter { $0.directoryPaths == nil && ($0.kind == .create || $0.kind == .modify) }
        guard plan.project == grant.project, plan.device == grant.grantor, !intent.isEmpty,
              plan.sequence == 1, !ids.isEmpty || action == .apply, ids.count == plan.items.count,
              Set(targets.keys) == ids,
              Set(destinations.keys) == Set(plan.items.filter { $0.kind == .move }.map(\.id)),
              Set(predecessors.keys) == (action == .apply ? [] : ids),
              Set(predecessors.values).count == predecessors.count,
              ids.isDisjoint(with: predecessors.values),
              Set(incoming.keys) == (action == .apply ? [] : Set(writing.map(\.id))),
              ids.isEmpty || ProjectEditBudget.classify(plan.items) != .blocked else { throw ProjectIO.changed }

        var names = Set<String>()
        for item in plan.items {
            let destination = destinations[item.id]
            guard item.status == .pending, let source = targets[item.id],
                  grant.binding.access.allows(item.kind, path: item.name, destination: item.destination),
                  source.path.value.utf8.elementsEqual(item.name.utf8), names.insert(source.path.key).inserted,
                  destination?.directoryIDs == nil else { throw ProjectIO.changed }
            if let paths = item.directoryPaths {
                guard plan.items.count == 1, item.kind == (action == .undo ? .delete : .create),
                      item.destination == nil, item.before == nil, item.after == nil,
                      item.beforeBytes == 0, item.afterBytes == 0, item.beforeDigest == nil, item.afterDigest == nil,
                      grant.binding.access.recursive, source.pin == nil, source.digest == nil,
                      let declared = source.directoryPaths, declared.map({ Data($0.utf8) }) == paths.map({ Data($0.utf8) }),
                      paths.allSatisfy({ ProjectEditRiskPolicy.target($0) != .blocked }),
                      let ids = source.directoryIDs, ids.count == (action == .undo ? paths.count : 0)
                else { throw ProjectIO.changed }
                continue
            }
            guard source.directoryIDs == nil, source.digest == item.beforeDigest,
                  (source.pin == nil) == (item.kind == .create),
                  (item.before == nil) == (item.kind == .create), (item.after == nil) == (item.kind == .delete),
                  item.destination == destination?.path.value,
                  (item.kind == .move) == (item.beforeDigest == item.afterDigest)
            else { throw ProjectIO.changed }
            if let destination {
                guard destination.pin == nil, destination.digest == nil, names.insert(destination.path.key).inserted,
                      let name = item.destination, name.utf8.elementsEqual(destination.path.value.utf8)
                else { throw ProjectIO.changed }
            }
            try Self.bytes(item.before, size: item.beforeBytes, digest: item.beforeDigest)
            try Self.bytes(item.after, size: item.afterBytes, digest: item.afterDigest)
        }
    }

    private static func bytes(_ text: String?, size: Int, digest: String?) throws {
        guard let text else {
            guard digest == nil, size == 0 else { throw ProjectIO.changed }
            return
        }
        guard size == text.utf8.count, size <= ProjectEditBudget.hardFileBytes, !text.utf8.contains(where: { $0 < 32 && ![9, 10, 12, 13].contains($0) }),
              LocalImport.digest(Data(text.utf8)) == digest else { throw ProjectIO.changed }
    }

    private func proposalSeal() throws -> String {
        var basis = plan
        basis.fingerprint = ""
        basis.sequence = 1
        for i in basis.items.indices {
            basis.items[i].status = .pending
            basis.items[i].reason = nil
        }
        let ids = basis.items.map(\.id)
        var fields = try [
            "project.edits.batch.1", TaskBasis.fingerprint(basis), TaskBasis.fingerprint(grant),
            chat.uuidString, origin.uuidString, requester.uuidString, policy?.uuidString ?? "", intent,
            action.rawValue, TaskBasis.fingerprint(ids.map { targets[$0] }),
            TaskBasis.fingerprint(ids.map { destinations[$0] }),
            TaskBasis.fingerprint(ids.map { predecessors[$0] }), TaskBasis.fingerprint(ids.map { incoming[$0] })
        ]
        if let remoteAdmission { fields.append(try TaskBasis.fingerprint(remoteAdmission)) }
        if let steeringStamp { fields += ["steering", steeringStamp] }
        return try TaskBasis.fingerprint(fields)
    }

    mutating func authorize(_ choice: ProjectEditDecision?, device: UUID) throws {
        guard revision > 0, selected == nil, plan.expires > .now, receipts.isEmpty,
              plan.fingerprint == (try proposalSeal()) else { throw ProjectIO.changed }
        try validateProposal()
        let ids = plan.items.map(\.id)
        if let choice {
            guard choice.id == plan.id, choice.sequence == plan.sequence,
                  choice.fingerprint == plan.fingerprint, Set(choice.selected).count == choice.selected.count,
                  Set(choice.selected).isSubset(of: ids) else { throw ProjectIO.changed }
            selected = choice.selected
            approver = device
        } else {
            guard device == requester, action != .apply || plan.items.allSatisfy({ $0.directoryPaths == nil })
            else { throw ProjectIO.changed }
            selected = ids
            automatic = true
        }
        for i in plan.items.indices where selected?.contains(plan.items[i].id) != true {
            setStatus(i, .denied)
        }
        plan.sequence += 1
    }

    mutating func setStatus(_ index: Int, _ status: ProjectEditStatus, reason: String? = nil,
                            receipt: ProjectEditReceipt? = nil) {
        let id = plan.items[index].id
        plan.items[index].status = status
        plan.items[index].reason = reason
        if let receipt {
            receipts[id] = receipt
            if let deadline = receipt.expires { expires = max(expires, deadline) }
        }
        receipts[id]?.status = status
        if status == .dispatched {
            // Keep ambiguous results out of the ordinary expiry queue while
            // an operator can still reconcile. Reads never extend the lease.
            expires = max(expires, .now.addingTimeInterval(86_400))
        }
    }

    mutating func stopRemainder() {
        for index in plan.items.indices where plan.items[index].status == .pending {
            setStatus(index, .skipped)
        }
    }
}
