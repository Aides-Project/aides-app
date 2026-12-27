import AidesCore
import Foundation

extension ProjectEditVersionChain {
    /// Called under the journal lease, both when requesting redo and when
    /// deciding a review. The history excludes the review being decided.
    func redoItem(id: UUID, history: [ProjectEditBatch]) throws -> ProjectEditItem {
        let now = Date.now
        guard file.canRedo, file.undone, let source, head.batch.action == .undo,
              let deadline = head.receipt.expires, deadline > now,
              !history.contains(where: { $0.plan.id == id || $0.plan.items.contains { $0.id == id } })
        else { throw ProjectIO.changed }

        // Rebuild the stacks in dispatch order. A later apply permanently
        // discards this branch even when undone back to byte-identical input.
        // Conversely, undoing and redoing *earlier* turns can legitimately
        // update the current inode stamp without discarding this branch.
        let grant = head.batch.grant
        let lineage = try ProjectEditLineage(batches: history, grant: grant, now: now)
        guard let segment = lineage.history(run: head.batch.plan.run).first(where: { $0.id == file.id }),
              lineage.isCurrentRedo(segment, source: source, destination: destination),
              segment.head.batch.plan.id == head.batch.plan.id,
              segment.head.item == head.item, segment.head.receipt == head.receipt,
              segment.steps.map(\.item.id) == steps.map(\.item.id)
        else { throw ProjectIO.changed }

        let first = segment.first.item
        let last = segment.last.item
        let kind = segment.kind
        guard source.digest == first.beforeDigest,
              (head.receipt.recovery != nil) == (first.directoryPaths == nil && (kind == .create || kind == .modify)),
              grant.binding.access.allows(kind, path: first.name, destination: last.destination)
        else { throw ProjectIO.changed }
        try source.validate(grant: grant)
        try destination?.validate(grant: grant)

        // The text is for risk classification, review and byte verification.
        // Execution consumes the undo receipt's exact saved object via incoming.
        return .init(id: id, kind: kind, name: first.name, destination: last.destination,
                     before: first.before, after: last.after,
                     beforeDigest: first.beforeDigest, afterDigest: last.afterDigest,
                     beforeBytes: first.beforeBytes, afterBytes: last.afterBytes, status: .pending,
                     directoryPaths: first.directoryPaths)
    }
}
