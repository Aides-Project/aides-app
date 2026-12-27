import AidesCore
import Foundation

extension ProjectToolEdit {
    static func step(run: UUID, operation id: UUID) throws -> Int? {
        try (0..<maxSteps).first { try operation(run: run, step: $0) == id }
    }
}

extension ServerState {
    /// Older single-call waits predate editWaitID. They can only be resumed
    /// by the original operation, never by a subsequent tool invocation.
    func waitingEditID(_ run: UUID) throws -> UUID {
        if let id = context.requests[run]?.editWaitID {
            guard try ProjectToolEdit.step(run: run, operation: id) != nil else { throw ProjectIO.changed }
            return id
        }
        return try ProjectToolEdit.operation(run: run)
    }
}

/// Only the execution owner can establish exact continuity, using its private
/// journal. A fresh model offer alone cannot authorize overwriting a version
/// that a person or another task installed between two steps.
struct ProjectEditStepDependency {
    let prior: [ProjectEditItem]
    private var latest = [String: ProjectEditVersion]()

    init(_ step: Int, grant: ProjectEditGrant, intent: ProjectEditIntent,
         history: [ProjectEditBatch], deciding: UUID? = nil) throws {
        let previous = history.filter { $0.plan.run == intent.task && $0.plan.id != deciding }
        guard (0..<ProjectToolEdit.maxSteps).contains(step), previous.count == step,
              step == 0 || intent.directoryPath == nil else { throw ProjectIO.changed }
        var ordered = [ProjectEditItem]()
        var order = 0
        for i in 0..<step {
            let operation = try ProjectToolEdit.operation(run: intent.task, step: i)
            guard let batch = previous.first(where: { $0.plan.id == operation }),
                  batch.action == .apply, batch.grant == grant, batch.origin == intent.origin,
                  batch.requester == intent.device, batch.chat == intent.chat,
                  batch.policy == intent.setting?.version, batch.selected != nil, !batch.plan.items.isEmpty
            else { throw ProjectIO.changed }
            for item in batch.plan.items {
                guard item.status == .verified, let receipt = batch.receipts[item.id],
                      receipt.status == .verified, receipt.verifiedAt != nil, receipt.order > order,
                      (receipt.expires ?? .distantPast) > .now else { throw ProjectIO.changed }
                order = receipt.order
                ordered.append(item)
                if item.kind == .modify {
                    latest[try ProjectRelativePath(item.name).key] = .init(batch: batch, item: item, receipt: receipt)
                }
            }
        }
        prior = ordered
    }

    func validate(_ source: ProjectEditTarget, kind: ProjectEditKind) throws {
        guard !prior.isEmpty else { return }
        guard kind == .modify, let version = latest[source.path.key],
              source.path.value.utf8.elementsEqual(version.item.name.utf8),
              source.parents == version.batch.targets[version.item.id]?.parents,
              source.pin != nil, source.pin == version.receipt.pin, source.digest == version.item.afterDigest
        else { throw ProjectIO.changed }
    }

    /// Recheck the same dependency before a suspended decision or remote
    /// commit. No intervening reversal, skipped item or missing step is safe.
    static func recheck(_ batch: ProjectEditBatch, intent: ProjectEditIntent,
                        history: [ProjectEditBatch]) throws -> [ProjectEditItem] {
        guard let step = try ProjectToolEdit.step(run: intent.task, operation: batch.plan.id) else {
            throw ProjectIO.changed
        }
        let evidence = try Self(step, grant: batch.grant, intent: intent, history: history, deciding: batch.plan.id)
        for item in batch.plan.items {
            guard let source = batch.targets[item.id] else { throw ProjectIO.changed }
            try evidence.validate(source, kind: item.kind)
        }
        return evidence.prior
    }
}
