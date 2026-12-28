import AidesCore
import Foundation

/// All methods run under the workspace's ProjectEditJournal.access lease.
/// A single private index publishes new versions. Never infer a dispatch
/// from an uncommitted file, or a permission to replay from an expired one.
extension ProjectEditJournal {
    private static let batchIndexName = "edit-batches.index"
    private static let batchError = StorageError("Project edit history is unavailable.")
    private static let batchLimit = 512
    private static let historyBytes = 128 << 20
    private static let identifierLimit = 262_144

    private struct Blob: Codable, Equatable {
        let id: UUID
        let digest: String
        var name: String { id.uuidString + ".batch" }
    }

    private struct BatchEntry: Codable {
        let blob: Blob
        let revision: Int
        let project: UUID
        let expires: Date
        let reservation: Int
        let unresolved: Set<UUID>
    }

    private struct BatchIndex: Codable {
        let workspace: UUID
        var format = 1
        var revision = 0
        var order = 0
        var consumedOrder = 0
        var entries = [UUID: BatchEntry]()
        // Sticky operation and item IDs only. Never retain expired paths,
        // content, grants, file digests or recovery locations as tombstones.
        var used = Set<UUID>()
        var discard = [Blob]()
    }

    private func batchIndex() throws -> BatchIndex {
        guard let data = try readData(Self.batchIndexName) else {
            guard try !dataNames().contains(where: { $0.hasSuffix(".batch") }) else { throw Self.batchError }
            return BatchIndex(workspace: workspace)
        }
        let bytes = data.dropLast(64)
        guard data.suffix(64).elementsEqual(LocalImport.digest(bytes).utf8),
              let index = try? JSONDecoder().decode(BatchIndex.self, from: bytes),
              index.workspace == workspace, index.format == 1, index.revision >= 0,
              index.consumedOrder >= 0, index.order >= index.consumedOrder,
              index.entries.count <= Self.batchLimit, index.used.count <= Self.identifierLimit,
              index.used.isSuperset(of: index.entries.keys),
              index.entries.values.allSatisfy({
                  $0.revision > 0 && $0.revision <= index.revision && (1...(32 << 20)).contains($0.reservation)
              }) else { throw Self.batchError }
        return index
    }

    private func publish(_ index: BatchIndex) throws {
        var data = try JSONEncoder().encode(index)
        data.append(contentsOf: LocalImport.digest(data).utf8)
        try saveData(data, name: Self.batchIndexName, inserting: try readData(Self.batchIndexName) == nil)
    }

    /// The vault may already have recorded verification when the host stopped
    /// before publishing the final batch. Keep the slot through reconciliation.
    func unresolvedEditItems() throws -> Set<UUID> {
        try batchIndex().entries.values.reduce(into: Set<UUID>()) { $0.formUnion($1.unresolved) }
    }

    private func unresolved(_ batch: ProjectEditBatch) -> Set<UUID> {
        Set(batch.plan.items.filter { $0.status == .dispatched || $0.status == .unknown }.map(\.id))
    }

    /// A crash may leave a staged payload or a superseded version. Only the
    /// index can name it for removal, and the bytes must still be ours.
    private func discardBlobs(_ index: BatchIndex) throws {
        for blob in index.discard {
            guard !index.entries.values.contains(where: { $0.blob.id == blob.id }) else { throw Self.batchError }
            guard let data = try readData(blob.name) else { continue }
            guard LocalImport.digest(data) == blob.digest else { throw Self.batchError }
            try removeData(blob.name, matching: data)
        }
    }

    private func readBatch(_ id: UUID, _ entry: BatchEntry) throws -> ProjectEditBatch {
        guard let data = try readData(entry.blob.name, limit: entry.reservation),
              LocalImport.digest(data) == entry.blob.digest,
              let batch = try? JSONDecoder().decode(ProjectEditBatch.self, from: data),
              batch.grant.workspace == workspace, batch.plan.id == id, batch.plan.project == entry.project,
              batch.revision == entry.revision, batch.expires == entry.expires,
              unresolved(batch) == entry.unresolved else { throw Self.batchError }
        return batch
    }

    /// A status check must neither reconcile a dispatch nor clean up other batches.
    func progressBatch(_ id: UUID, project: UUID) throws -> ProjectEditBatch {
        guard let entry = try batchIndex().entries[id], entry.project == project, entry.expires > .now
        else { throw Self.batchError }
        return try readBatch(id, entry)
    }

    func batches(project: UUID? = nil) throws -> [ProjectEditBatch] {
        var index = try batchIndex()
        let now = Date.now
        if index.entries.values.contains(where: { $0.unresolved.isEmpty && $0.expires <= now }) {
            try purgeBatches(now: now)
            index = try batchIndex()
        }
        return try index.entries.filter { project == nil || $0.value.project == project }
            .map { try readBatch($0.key, $0.value) }.sorted { $0.revision < $1.revision }
    }

    /// A read-only inquiry can use retained dependencies to reconstruct
    /// the lineage but must not purge, reconcile, or extend any deadline.
    func recallBatches(project: UUID) throws -> [ProjectEditBatch] {
        let index = try batchIndex()
        return try index.entries.filter { $0.value.project == project }
            .map { try readBatch($0.key, $0.value) }.sorted { $0.revision < $1.revision }
    }

    /// The workspace lease covers plan publication, authorization and all
    /// subsequent dispatches. An approved selection can predate another
    /// project's lost receipt, so test both admission points. Never include
    /// other projects in the caller's history or reconcile their grants.
    func rejectUnresolvedOverlap(_ candidate: ProjectEditFootprint) throws {
        try rejectUnresolvedOverlap(candidate, index: batchIndex())
    }

    private func rejectUnresolvedOverlap(_ candidate: ProjectEditFootprint, index: BatchIndex) throws {
        try visitUnresolved(index: index, candidate.reject)
    }

    func visitUnresolved(_ visit: (ProjectEditFootprint) throws -> Void) throws {
        try visitUnresolved(index: batchIndex(), visit)
    }

    private func visitUnresolved(index: BatchIndex, _ visit: (ProjectEditFootprint) throws -> Void) throws {
        for (id, entry) in index.entries where !entry.unresolved.isEmpty {
            let batch = try readBatch(id, entry)
            try visit(ProjectEditFootprint(batch, matching: ProjectEditFootprint.unresolved))
        }
        try visitUnresolvedReviews(visit)
    }

    func nextEditOrder() throws -> Int {
        var index = try batchIndex()
        guard index.order < Int.max else { throw Self.batchError }
        index.order += 1
        try publish(index)
        return index.order
    }

    func saveBatch(_ batch: inout ProjectEditBatch) throws {
        let id = batch.plan.id
        var index = try batchIndex()
        var preparing = index
        guard batch.grant.workspace == workspace, index.revision < Int.max else { throw Self.batchError }
        let previous = index.entries[id]
        if let previous {
            guard previous.revision == batch.revision else { throw Self.batchError }
            let saved = try readBatch(id, previous)
            try validateUpdate(batch, from: saved, index: &index)
            if saved.selected == nil, let selected = batch.selected, !selected.isEmpty {
                let ids = Set(selected)
                try rejectUnresolvedOverlap(ProjectEditFootprint(batch) { ids.contains($0.id) }, index: index)
            }
        } else {
            let ids = [id] + batch.plan.items.map(\.id)
            guard batch.revision == 0, batch.receipts.isEmpty,
                  batch.plan.items.isEmpty ? batch.selected == [] : batch.selected == nil,
                  batch.plan.items.allSatisfy({ $0.status == .pending }),
                  Set(ids).count == ids.count, index.used.isDisjoint(with: ids),
                  index.used.count + ids.count <= Self.identifierLimit,
                  index.entries.count < Self.batchLimit else { throw Self.batchError }
            if !batch.plan.items.isEmpty {
                try rejectUnresolvedOverlap(ProjectEditFootprint(batch) { _ in true }, index: index)
            }
            index.used.formUnion(ids)
        }

        var next = batch
        next.revision = index.revision + 1
        let data = try JSONEncoder().encode(next)
        // Reserve room for the final receipts before authorizing any edits.
        let reservation = previous?.reservation ?? min(32 << 20, data.count + (96 << 10) * batch.plan.items.count)
        guard data.count <= reservation,
              previous != nil || index.entries.values.reduce(reservation, { $0 + $1.reservation }) <= Self.historyBytes,
              (try? JSONDecoder().decode(ProjectEditBatch.self, from: data)) == next else { throw Self.batchError }

        try discardBlobs(index)
        let blob = Blob(id: UUID(), digest: LocalImport.digest(data))
        preparing.discard = [blob]
        try publish(preparing)
        try saveData(data, name: blob.name, inserting: true)
        index.revision = next.revision
        index.entries[id] = BatchEntry(blob: blob, revision: next.revision, project: batch.plan.project,
                                       expires: batch.expires, reservation: reservation, unresolved: unresolved(batch))
        index.discard = previous.map { [$0.blob] } ?? []
        try publish(index)
        batch = next
        // A failure here must never make a committed dispatch appear absent.
        // The next publisher or scheduled purge will retry the exact deletion.
        try? discardBlobs(index)
    }

    private func validateUpdate(_ batch: ProjectEditBatch, from saved: ProjectEditBatch,
                                index: inout BatchIndex) throws {
        guard batch.plan.fingerprint == saved.plan.fingerprint, batch.plan.run == saved.plan.run,
              batch.plan.project == saved.plan.project, batch.grant == saved.grant,
              batch.expires >= saved.expires, batch.plan.items.map(\.id) == saved.plan.items.map(\.id),
              saved.selected == nil || (batch.selected == saved.selected && batch.approver == saved.approver &&
                                        batch.automatic == saved.automatic) else { throw Self.batchError }
        for (before, current) in zip(saved.plan.items, batch.plan.items) {
            guard before.status == .pending || before.status == .dispatched || before.status == .unknown ||
                    current == before else { throw Self.batchError }
            if let receipt = batch.receipts[current.id] {
                guard batch.selected?.contains(current.id) == true, receipt.status == current.status,
                      saved.receipts[current.id] != nil || current.status == .dispatched else { throw Self.batchError }
            } else if [.dispatched, .unknown, .verified].contains(current.status) {
                throw Self.batchError
            }
        }
        for (id, old) in saved.receipts {
            guard let receipt = batch.receipts[id], receipt.order == old.order,
                  old.status == .dispatched || old.status == .unknown || receipt == old else { throw Self.batchError }
        }
        for order in batch.receipts.filter({ saved.receipts[$0.key] == nil }).values.map(\.order).sorted() {
            guard order > index.consumedOrder, order <= index.order else { throw Self.batchError }
            index.consumedOrder = order
        }
    }

    /// An inverse consumes only the first recovery slot of a folded segment.
    /// Replaying its *evidence* still needs the later verified edits, including
    /// any intervening round that restored an inode with a different ctime.
    /// Keep the journal facts without renewing any item's vault deadline.
    private func retainedBatches(_ index: BatchIndex, now: Date) throws -> Set<UUID> {
        struct Turn: Hashable { let project, binding, run: UUID }
        struct Location: Hashable {
            let project, binding: UUID
            let key: String
        }
        struct Dependency {
            let predecessor: UUID
            let order: Int
            let locations: [Location]
        }
        var owners = [UUID: (batch: UUID, order: Int?)]()
        var turns = [UUID: Turn](), verified = [Turn: [UUID]]()
        var history = [Location: [(batch: UUID, order: Int)]]()
        var dependencies = [UUID: [Dependency]]()
        var keep = Set<UUID>()
        for (id, entry) in index.entries {
            let batch = try readBatch(id, entry)
            let turn = Turn(project: entry.project, binding: batch.grant.binding.revision, run: batch.plan.run)
            turns[id] = turn
            if entry.expires > now || !entry.unresolved.isEmpty { keep.insert(id) }
            if batch.plan.items.contains(where: { $0.status == .verified }) {
                verified[turn, default: []].append(id)
            }
            for item in batch.plan.items {
                let order = batch.receipts[item.id]?.order
                guard owners.updateValue((id, order), forKey: item.id) == nil else { throw Self.batchError }
                let locations = [batch.targets[item.id], batch.destinations[item.id]].compactMap { target in
                    target.map { Location(project: turn.project, binding: turn.binding, key: $0.path.key) }
                }
                if item.status == .verified, let order {
                    for location in locations { history[location, default: []].append((id, order)) }
                }
                if let predecessor = batch.predecessors[item.id] {
                    let reviewing = item.status == .pending && batch.plan.expires > now
                    let link = Dependency(predecessor: predecessor, order: order ?? (reviewing ? Int.max : 0),
                                          locations: locations)
                    dependencies[id, default: []].append(link)
                }
            }
        }

        var pending = Array(keep)
        func retain(_ id: UUID) {
            if keep.insert(id).inserted { pending.append(id) }
        }
        while let id = pending.popLast() {
            if let turn = turns[id] {
                for sibling in verified.removeValue(forKey: turn) ?? [] { retain(sibling) }
            }
            for link in dependencies[id] ?? [] {
                guard let parent = owners[link.predecessor] else { continue }
                retain(parent.batch)
                guard let start = parent.order else { continue }
                // Moves affect both stacks. Match only the same grant and
                // folded location used by ProjectEditLineage, never revision
                // timestamps or an unrelated edit to another file.
                for location in link.locations {
                    for step in history[location] ?? [] where start < step.order && step.order < link.order {
                        retain(step.batch)
                    }
                }
            }
        }
        return keep
    }

    func purgeBatches(now: Date = .now) throws {
        var index = try batchIndex()
        try discardBlobs(index)
        let dirty = !index.discard.isEmpty
        index.discard = []
        if index.entries.values.contains(where: { $0.unresolved.isEmpty && $0.expires <= now }) {
            let keep = try retainedBatches(index, now: now)
            for (id, entry) in index.entries where !keep.contains(id) {
                index.discard.append(entry.blob)
                index.entries[id] = nil
            }
        }
        guard dirty || !index.discard.isEmpty else { return }
        try publish(index)
        if !index.discard.isEmpty {
            try discardBlobs(index)
            index.discard = []
            try publish(index)
        }
    }
}
