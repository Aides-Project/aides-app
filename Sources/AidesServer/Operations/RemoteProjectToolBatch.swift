import AidesCore
import Foundation

/// Reconstruct the precise candidate set from the in-memory offer. The file
/// owner verifies physical identity and executable flags separately. Neither
/// side may promote a reviewed edit to an unattended one on its own.
struct RemoteProjectToolBatch {
    let items: [ProjectEditItem]
    let routine: Bool
    private let intent: ProjectEditIntent

    init(_ commands: [ProjectToolEdit], grant: ProjectEditGrant, intent: ProjectEditIntent, step: Int = 0) throws {
        self.intent = intent
        guard grant.remoteSelection != nil, intent.target == grant.grantor,
              intent.revision == grant.binding.revision, intent.project == grant.project,
              intent.workspace == grant.workspace, intent.area == grant.area,
              (1...ProjectEditBudget.hardItems).contains(commands.count) else { throw ProjectIO.changed }
        let names = commands.flatMap { [$0.input.name, $0.input.destination].compactMap { $0 } }
        guard (step == 0 ? intent.covers(names) :
               intent.directoryPath == nil && commands.allSatisfy { $0.input.kind == .modify }),
              Set(try names.map { try ProjectRelativePath($0).key }).count == names.count,
              names.allSatisfy({ ProjectEditRiskPolicy.target($0) != .blocked }) else { throw ProjectIO.changed }
        let operation = try ProjectToolEdit.operation(run: intent.task, step: step)
        var items = [ProjectEditItem]()
        for command in commands {
            try Task.checkCancellation()
            let input = command.input
            let id = try OperationGateway.operationID(TaskBasis.fingerprint([operation.uuidString, input.name]))
            guard case .remote(let path, _, _, let before) = command.source, !input.model, input.id == id,
                  path.value.utf8.elementsEqual(input.name.utf8),
                  (input.kind == .create) == (before == nil),
                  (intent.directoryPath == nil && (input.kind == .create || input.kind == .modify)) == (input.text != nil),
                  intent.directoryPath == nil || (intent.requiresReview && grant.binding.access.recursive &&
                      input.kind == .create && input.name == intent.directoryPath && commands.count == 1),
                  intent.allows(input.kind, path: input.name, destination: input.destination),
                  grant.binding.access.allows(input.kind, path: input.name, destination: input.destination)
            else { throw ProjectIO.changed }
            try command.source.validate(grant: grant)
            if let destination = input.destination {
                guard case .remote(let path, _, _, nil) = command.destination,
                      path.value.utf8.elementsEqual(destination.utf8) else { throw ProjectIO.changed }
                try command.destination?.validate(grant: grant)
            } else if command.destination != nil { throw ProjectIO.changed }
            let after = input.kind == .move ? before : input.text
            if input.kind == .modify, let before, let after, before.utf8.elementsEqual(after.utf8) { continue }
            items.append(.init(id: id, kind: input.kind, name: input.name, destination: input.destination,
                               before: before, after: after,
                               beforeDigest: before.map { LocalImport.digest(Data($0.utf8)) },
                               afterDigest: after.map { LocalImport.digest(Data($0.utf8)) },
                               beforeBytes: before?.utf8.count ?? 0, afterBytes: after?.utf8.count ?? 0,
                               status: .pending))
        }
        self.items = items
        if items.isEmpty {
            routine = false
        } else {
            let risk = ProjectEditRiskPolicy.risk(items)
            let rule = try Policy().editRule(grant: grant, setting: intent.setting, items: items, risk: risk)
            guard rule == .routine || rule == .human else { throw ProjectIO.changed }
            routine = !intent.requiresReview && !commands.contains(where: \.forceReview) && rule == .routine
        }
    }

    /// Do not infer the number of writes from the net summary. Verify each
    /// non-merged operation and its byte counts before issuing a permit.
    func verifyPrior(_ history: [[ProjectEditItem]], step: Int, automatic: Bool) throws {
        guard history.count == step else { throw ProjectIO.changed }
        guard step > 0 else { return }
        var latest = [String: ProjectEditItem]()
        for (i, group) in history.enumerated() {
            let operation = try ProjectToolEdit.operation(run: intent.task, step: i)
            guard ProjectEditBudget.classify(group) != .blocked else { throw ProjectIO.changed }
            for row in group {
                let id = try OperationGateway.operationID(TaskBasis.fingerprint([operation.uuidString, row.name]))
                guard row.id == id, row.status == .verified, row.before == nil, row.after == nil,
                      row.directoryPaths == nil, intent.allows(row.kind, path: row.name, destination: row.destination)
                else { throw ProjectIO.changed }
                if i > 0 { try Self.continues(row, latest: latest) }
                latest[try ProjectRelativePath(row.name).key] = row
            }
        }
        for item in items { try Self.continues(item, latest: latest) }
        if automatic {
            guard ProjectEditBudget.classify(items, prior: history.flatMap { $0 }) == .ordinary else {
                throw ProjectIO.changed
            }
        }
    }

    private static func continues(_ item: ProjectEditItem, latest: [String: ProjectEditItem]) throws {
        guard item.kind == .modify, let previous = latest[try ProjectRelativePath(item.name).key],
              previous.kind == .modify, previous.name.utf8.elementsEqual(item.name.utf8),
              item.beforeDigest != nil, item.beforeDigest == previous.afterDigest,
              item.beforeBytes == previous.afterBytes else { throw ProjectIO.changed }
    }

    /// The helper returns digests and byte counts only. Match UTF-8 exactly,
    /// including Unicode normalization and the slot reserved for a move.
    func verify(_ projected: [ProjectEditItem]) throws {
        guard projected.count == items.count else { throw ProjectIO.changed }
        for (item, row) in zip(items, projected) {
            guard intent.matchesDirectory(path: item.name, levels: row.directoryPaths),
                  row.id == item.id, row.kind == item.kind, row.name.utf8.elementsEqual(item.name.utf8),
                  row.destination.map({ Data($0.utf8) }) == item.destination.map({ Data($0.utf8) }),
                  row.before == nil, row.after == nil,
                  row.beforeDigest == item.beforeDigest, row.beforeBytes == item.beforeBytes,
                  row.afterDigest == item.afterDigest, row.afterBytes == item.afterBytes else { throw ProjectIO.changed }
        }
    }
}
