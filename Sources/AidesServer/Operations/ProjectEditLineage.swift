import AidesCore
import Foundation

/// Private facts from the dispatch journal. Only the file summary is suitable
/// for returning to a client, never any version, slot, or recovery pin.
struct ProjectEditVersion {
    let batch: ProjectEditBatch
    let item: ProjectEditItem
    let receipt: ProjectEditReceipt
}

struct ProjectEditVersionChain {
    let file: ProjectEditFile
    let steps: [ProjectEditVersion]
    let head: ProjectEditVersion
    let source: ProjectEditTarget?
    let destination: ProjectEditTarget?
}

struct ProjectEditSegment {
    let first: ProjectEditVersion
    var steps: [ProjectEditVersion]
    // For a combined A -> B -> C, the A slot is the one consumed by
    // undo. After any reversal the new receipt owns the next inverse.
    var head: ProjectEditVersion
    var last: ProjectEditVersion { steps.last ?? first }
    var undone: Bool { head.batch.action == .undo }
    var id: UUID { first.item.id }
    var kind: ProjectEditKind {
        if first.item.kind == .create { return .create }
        return last.item.kind
    }

    func accepts(_ next: ProjectEditVersion) -> Bool {
        first.item.directoryPaths == nil && next.item.directoryPaths == nil &&
            head.batch.action == .apply && first.batch.plan.run == next.batch.plan.run &&
            first.batch.origin == next.batch.origin && first.batch.chat == next.batch.chat &&
            last.batch.plan.id != next.batch.plan.id && last.item.kind != .move && next.item.kind != .move &&
            last.item.feeds(next.item)
    }

    func inverseMatches(_ next: ProjectEditVersion) -> Bool {
        let undo = !undone
        let source = undo ? last.item : first.item
        let target = undo ? first.item : last.item
        let current = next.item
        let name = undo ? source.destination ?? source.name : source.name
        let destination = kind == .move ? (undo ? first.item.name : last.item.destination) : nil
        return next.batch.action == (undo ? .undo : .redo) &&
            next.batch.plan.run == first.batch.plan.run && next.batch.chat == first.batch.chat &&
            next.batch.origin == first.batch.origin && next.batch.incoming[current.id] == head.receipt.recovery &&
            current.directoryPaths == first.item.directoryPaths &&
            current.name.utf8.elementsEqual(name.utf8) && current.destination == destination &&
            current.beforeDigest == (undo ? source.afterDigest : source.beforeDigest) &&
            current.afterDigest == (undo ? target.beforeDigest : target.afterDigest)
    }
}

/// The full stamp (including ctime) must match between writes. The only way
/// a changed stamp can become current is a new verified host receipt.
private struct EditPosition {
    let path: ProjectRelativePath
    let parents: [String]
    let pin: ComponentFilePin?
    let digest: String?
    let directory: ProjectEditTarget?

    init(_ location: ProjectEditTarget, pin: ComponentFilePin?, digest: String?) {
        directory = location.directoryIDs == nil ? nil : location
        path = location.path
        parents = location.parents
        self.pin = pin
        self.digest = digest
    }

    func matches(_ target: ProjectEditTarget) -> Bool {
        path.value.utf8.elementsEqual(target.path.value.utf8) && parents == target.parents &&
            pin == target.pin && digest == target.digest && directory?.directoryIDs == target.directoryIDs
    }

    func current(grant: ProjectEditGrant) throws -> ProjectEditTarget {
        if let directory {
            try directory.validate(grant: grant)
            return directory
        }
        let target = try pin == nil ? ProjectEditTarget.vacant(grant: grant, path: path.value)
            : ProjectEditTarget.read(grant: grant, path: path.value).target
        guard matches(target) else { throw ProjectIO.changed }
        return target
    }
}

/// Rebuild per-location stacks in *dispatch* order, not batch save order.
/// A move claims both positions, including the newly vacant origin.
struct ProjectEditLineage {
    private struct Slot {
        var position: EditPosition?
        var applied: [UUID] = []
        var undone: [UUID] = []
        func top(redo: Bool) -> UUID? { redo ? undone.last : applied.last }
    }

    private var slots = [String: Slot]()
    private var segments = [UUID: ProjectEditSegment]()
    private var heads = [UUID: UUID]()
    private var unresolved = Set<String>()
    private var incomplete = Set<String>()
    private var reviewing = Set<UUID>()
    private var lastApply = [String: Int]()

    init(batches: [ProjectEditBatch], grant: ProjectEditGrant, now: Date) throws {
        var events = [ProjectEditVersion]()
        var ids = Set<UUID>()
        for batch in batches {
            guard batch.grant == grant, batch.plan.project == grant.project, batch.plan.device == grant.grantor
            else { throw ProjectIO.changed }
            for item in batch.plan.items {
                guard ids.insert(item.id).inserted, let source = batch.targets[item.id] else { throw ProjectIO.changed }
                switch item.status {
                case .verified:
                    guard let receipt = batch.receipts[item.id], receipt.status == .verified,
                          receipt.verifiedAt != nil, receipt.expires != nil,
                          item.directoryPaths == source.directoryPaths,
                          (receipt.directoryIDs != nil) == (item.directoryPaths != nil),
                          (receipt.pin == nil) == (item.kind == .delete || item.directoryPaths != nil),
                          (receipt.recovery != nil) == (item.directoryPaths == nil &&
                              (item.kind == .delete || item.kind == .modify)),
                          (receipt.pin?.size ?? 0) == item.afterBytes, receipt.pin == nil || receipt.pin?.version != nil
                    else { throw ProjectIO.changed }
                    events.append(.init(batch: batch, item: item, receipt: receipt))
                case .unknown, .dispatched:
                    unresolved.insert(source.path.key)
                    for path in item.directoryPaths ?? [] { unresolved.insert(try ProjectRelativePath(path).key) }
                    if let target = batch.destinations[item.id] { unresolved.insert(target.path.key) }
                case .pending:
                    if batch.plan.expires > now, let id = batch.predecessors[item.id] { reviewing.insert(id) }
                default: break
                }
            }
        }
        // Persisted reversals fix the original grouping boundary. Otherwise
        // a later write still inside its own window must remain recoverable
        // even after the start of a previously folded chain has expired.
        let consumed = Set(events.compactMap { $0.batch.predecessors[$0.item.id] })
        var order = 0
        for event in events.sorted(by: { $0.receipt.order < $1.receipt.order }) {
            guard event.receipt.order > order else { throw ProjectIO.changed }
            order = event.receipt.order
            try append(event, consumed: consumed, now: now)
        }
    }

    func history(run: UUID) -> [ProjectEditSegment] {
        segments.values.filter { $0.first.batch.plan.run == run }.sorted { $0.first.receipt.order < $1.first.receipt.order }
    }

    private mutating func append(_ event: ProjectEditVersion, consumed: Set<UUID>, now: Date) throws {
        let item = event.item
        guard let source = event.batch.targets[item.id] else { throw ProjectIO.changed }
        let destination = event.batch.destinations[item.id]
        let locations = [source, destination].compactMap { $0 }
        for target in locations {
            let key = target.path.key
            if slots[key]?.position?.matches(target) != true {
                // External replacement, including equal bytes, invalidates
                // both stacks. Never reconnect by name or content later.
                slots[key] = Slot()
            }
        }

        if event.batch.action == .apply {
            for target in locations {
                lastApply[target.path.key] = event.receipt.order
                for path in target.directoryPaths ?? [] { lastApply[try ProjectRelativePath(path).key] = event.receipt.order }
            }
            let prior = slots[source.path.key]?.applied.last
            if let prior, let segment = segments[prior], segment.accepts(event),
               segment.last.receipt.pin == source.pin, !consumed.contains(item.id),
               consumed.contains(prior) || (segment.head.receipt.expires ?? .distantPast) > now ||
                   (event.receipt.expires ?? .distantPast) <= now {
                segments[prior]?.steps.append(event)
                slots[source.path.key]?.undone.removeAll()
                if segment.first.item.kind == .create && item.kind == .delete {
                    // This round has restored the exact vacancy. An earlier
                    // move can once again claim it if both live ends agree.
                    slots[source.path.key]?.applied.removeLast()
                }
            } else {
                segments[item.id] = .init(first: event, steps: [event], head: event)
                heads[item.id] = item.id
                for target in locations {
                    slots[target.path.key]?.applied.append(item.id)
                    slots[target.path.key]?.undone.removeAll()
                }
            }
        } else {
            guard let previous = event.batch.predecessors[item.id], let id = heads.removeValue(forKey: previous),
                  let segment = segments[id], segment.inverseMatches(event) else { throw ProjectIO.changed }
            segments[id]?.head = event
            heads[item.id] = id
            // A retained inverse may outlive an intervening round that
            // restored the same inode with a new ctime. Keep the verified
            // fact, but never invent continuity or disable unrelated files.
            guard locations.allSatisfy({ slots[$0.path.key]?.top(redo: segment.undone) == id }) else {
                for location in locations {
                    incomplete.insert(location.path.key)
                    slots[location.path.key] = nil
                }
                return
            }
            for target in locations {
                let key = target.path.key
                if segment.undone {
                    slots[key]?.undone.removeLast()
                    slots[key]?.applied.append(id)
                } else {
                    slots[key]?.applied.removeLast()
                    slots[key]?.undone.append(id)
                }
            }
        }
        if destination != nil {
            slots[source.path.key]?.position = EditPosition(source, pin: nil, digest: nil)
        }
        let output = try item.directoryPaths == nil ? destination ?? source : source.directoryOutput(event.receipt)
        slots[output.path.key]?.position = EditPosition(output, pin: event.receipt.pin, digest: item.afterDigest)
    }

    private func block(_ segment: ProjectEditSegment, now: Date) -> String? {
        let first = segment.first, head = segment.head
        let initial = first.batch.targets[first.item.id]
        let moved = segment.last.batch.destinations[segment.last.item.id]
        let keys = [initial, moved].compactMap { $0?.path.key }
        if let folder = first.item.directoryPaths?.first, let key = try? ProjectRelativePath(folder).key {
            if unresolved.contains(where: { $0 == key || $0.hasPrefix(key + "/") }) { return "unknown" }
            if segment.undone && lastApply.contains(where: {
                ($0.key == key || $0.key.hasPrefix(key + "/")) && $0.value > head.receipt.order
            }) { return "conflict" }
        } else if moved == nil && first.item.beforeDigest == segment.last.item.afterDigest { return "unchanged" }
        guard unresolved.isDisjoint(with: keys) else { return "unknown" }
        guard incomplete.isDisjoint(with: keys) else { return "unavailable" }
        guard !reviewing.contains(head.item.id) else { return "review" }
        guard (head.receipt.expires ?? .distantPast) > now else { return "expired" }
        guard keys.allSatisfy({ slots[$0]?.top(redo: segment.undone) == segment.id }) else { return "conflict" }
        return nil
    }

    func isCurrentRedo(_ segment: ProjectEditSegment, source: ProjectEditTarget, destination: ProjectEditTarget?) -> Bool {
        guard let current = segments[segment.id], current.undone, current.head.item.id == segment.head.item.id,
              block(current, now: .now) == nil,
              source.path.value.utf8.elementsEqual(current.first.item.name.utf8),
              slots[source.path.key]?.position?.matches(source) == true else { return false }
        guard let name = current.last.item.destination else { return destination == nil }
        guard let destination, name.utf8.elementsEqual(destination.path.value.utf8) else { return false }
        return slots[destination.path.key]?.position?.matches(destination) == true
    }

    func project(_ segment: ProjectEditSegment, vault: ProjectEditRecovery, now: Date) -> ProjectEditVersionChain {
        let first = segment.first, last = segment.last, head = segment.head
        let before = first.item.before, after = last.item.after
        let diff = ProjectLineDiff(before: before, after: after, includeRows: false)
        let grant = first.batch.grant
        let name = first.item.name, destination = last.item.destination
        let initial = first.batch.targets[first.item.id]
        let moved = last.batch.destinations[last.item.id]
        let redo = segment.undone
        var source: ProjectEditTarget?
        var vacant: ProjectEditTarget?
        let reason: String?
        if let blocked = block(segment, now: now) {
            reason = blocked
        } else {
            do {
                let from = redo ? initial : moved ?? initial
                let to = moved == nil ? nil : (redo ? moved : initial)
                guard let from, let current = slots[from.path.key]?.position else { throw ProjectIO.changed }
                let actual = try current.current(grant: grant)
                let empty = try to.flatMap { try slots[$0.path.key]?.position?.current(grant: grant) }
                guard (to == nil || empty != nil), empty?.pin == nil else { throw ProjectIO.changed }
                let kind: ProjectEditKind
                if !redo && segment.kind == .create { kind = .delete }
                else if !redo && segment.kind == .delete { kind = .create }
                else { kind = segment.kind }
                if grant.binding.access.allows(kind, path: actual.path.value, destination: empty?.path.value),
                   try vault.deadline(item: head.item.id) == head.receipt.expires,
                   try vault.saved(item: head.item.id, now: now) == head.receipt.recovery {
                    reason = nil
                    source = actual
                    vacant = empty
                } else { reason = "unavailable" }
            } catch { reason = "conflict" }
        }
        let file = ProjectEditFile(id: segment.id, operation: first.batch.plan.id, order: first.receipt.order,
                                   kind: segment.kind, name: name, destination: destination, status: .verified,
                                   reason: reason, added: first.item.directoryPaths != nil || diff.replacedRange ? nil : diff.added,
                                   removed: first.item.directoryPaths != nil || diff.replacedRange ? nil : diff.removed, undone: redo,
                                   canUndo: !redo && reason == nil, canRedo: redo && reason == nil,
                                   expires: head.receipt.expires, action: .apply, directoryPaths: first.item.directoryPaths)
        return .init(file: file, steps: segment.steps, head: head, source: source, destination: vacant)
    }
}

extension OperationGateway {
    func editChains(run: UUID, batches: [ProjectEditBatch], device: UUID, state: ServerState) throws
        -> [ProjectEditVersionChain] {
        guard let first = batches.first(where: { $0.plan.run == run }) else { return [] }
        let grant = try policy.editGrant(project: first.plan.project, device: device, state: state,
                                         workspace: registry.workspace, revision: first.grant.binding.revision)
        return try editChains(run: run, batches: batches, grant: grant)
    }

    /// The resource process has only its local grant and recovery journal.
    /// Its caller has already checked the authenticated job against that grant.
    func editChains(run: UUID, batches: [ProjectEditBatch], grant: ProjectEditGrant) throws
        -> [ProjectEditVersionChain] {
        let now = Date.now
        let lineage = try ProjectEditLineage(batches: batches, grant: grant, now: now)
        let vault = ProjectEditRecovery(directory: registry.workspace, workspace: grant.workspace)
        return lineage.history(run: run).map { lineage.project($0, vault: vault, now: now) }
    }
}

extension OperationGateway {
    func editFiles(run: UUID, batches: [ProjectEditBatch], device: UUID, state: ServerState) throws
        -> [ProjectEditProjection] {
        try editChains(run: run, batches: batches, device: device, state: state).map { chain in
            ProjectEditProjection(file: chain.file, before: chain.steps.first?.item.before,
                                  after: chain.steps.last?.item.after)
        }
    }
}
