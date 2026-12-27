import AidesCore
import Foundation

/// A short-lived, fully preflighted set of substitutions. Only the first
/// command has a live file handle. Later commands require a fresh read of
/// their exact predecessor and verification by the resource device.
struct ProjectToolSteps: Sendable {
    let first: [ProjectToolEdit]
    let later: [[ProjectEditItem]]

    init(_ output: String, dispatch: ProjectToolOffer.Dispatch, intent: ProjectEditIntent,
         grant: ProjectEditGrant, message: String, step: Int) throws {
        guard intent.directoryPath == nil else { throw ProjectToolProposal.Invalid() }
        let offer = dispatch.offer
        let allowSteps = step == 0 && dispatch.local && dispatch.includeContents && dispatch.window == nil
        let groups = try ProjectToolProposal.sequence(output, nonce: offer.nonce,
            offered: Set(offer.files.map(\.reference)), allowSteps: allowSteps)
        let start = try offer.commands(groups[0], run: intent.task, step: step, intent: intent, grant: grant,
                                       limitedTo: dispatch.includeContents ? nil : message, window: dispatch.window)
        guard groups.count > 1 else {
            guard step == 0 || start.allSatisfy({ $0.input.kind == .modify }) else { throw ProjectToolProposal.Invalid() }
            first = start
            later = []
            return
        }

        var review = intent.requiresReview
        var fold = false
        var initial = [String: String]()
        for file in offer.files {
            guard let text = file.original else { throw ProjectToolProposal.Invalid() }
            if file.forceReview { review = true }
            if let target = file.target.local, try target.requiresExecutableReview(grant) { review = true }
            initial[file.target.path.value] = text
        }
        var current = initial
        var prior = [ProjectEditItem]()
        var batches = [[ProjectEditItem]]()
        var bytes = 0
        for (index, group) in groups.enumerated() {
            let operation = try ProjectToolEdit.operation(run: intent.task, step: index)
            var batch = [ProjectEditItem]()
            for edit in group {
                try Task.checkCancellation()
                guard let file = offer.files.first(where: { $0.reference == edit.reference }) else {
                    throw ProjectToolProposal.Invalid()
                }
                let path = file.target.path.value
                guard let original = initial[path], let before = current[path],
                      let after = try edit.candidate(original: before) else { throw ProjectToolProposal.Invalid() }
                if before.utf8.elementsEqual(after.utf8) {
                    // A no-op cannot establish a new version for a subsequent
                    // action. Materialize the final candidates once instead.
                    fold = true
                    continue
                }
                bytes += before.utf8.count + after.utf8.count
                guard bytes <= ProjectEditBudget.hardTotalBytes, after.utf8.count <= ProjectEditBudget.hardFileBytes,
                      prior.count + batch.count < ProjectEditBudget.hardItems else { throw ComponentAdapterError.limit }
                let id = try OperationGateway.operationID(TaskBasis.fingerprint([operation.uuidString, path]))
                func change(from source: String) -> ProjectEditItem {
                    .init(id: id, kind: .modify, name: path, destination: nil, before: source, after: after,
                          beforeDigest: LocalImport.digest(Data(source.utf8)),
                          afterDigest: LocalImport.digest(Data(after.utf8)),
                          beforeBytes: source.utf8.count, afterBytes: after.utf8.count, status: .pending)
                }
                // Check each cumulative prefix, including a destructive
                // intermediate version followed by a benign final version.
                switch ProjectEditRiskPolicy.risk([change(from: original)]) {
                case .blocked: throw ProjectToolProposal.Invalid()
                case .review: review = true
                case .ordinary: break
                }
                batch.append(change(from: before))
                current[path] = after
            }
            if !batch.isEmpty {
                let risk = ProjectEditRiskPolicy.risk(batch, prior: prior)
                switch try Policy().editRule(grant: grant, setting: intent.setting, items: batch, prior: prior, risk: risk) {
                case .routine: break
                case .human: review = true
                default: throw ProjectToolProposal.Invalid()
                }
            }
            prior.append(contentsOf: batch)
            if index > 0 { batches.append(batch) }
        }

        // Never write an intermediate version of a file with zero net
        // change. Aggregate risk is a lower bound on the net review.
        let unchanged = initial.contains { path, text in current[path]?.utf8.elementsEqual(text.utf8) == true }
        if review || fold || unchanged {
            first = try start.map { command in
                let name = command.input.name
                guard let text = current[name] else { throw ProjectToolProposal.Invalid() }
                let input = ProjectEditInput(id: command.input.id, kind: .modify, name: name, text: text)
                return ProjectToolEdit(input: input, offered: command.source, destination: nil, forceReview: review)
            }
            later = []
        } else {
            first = start
            later = batches
        }
    }

    static func commands(_ batch: [ProjectEditItem], from offer: ProjectToolOffer) throws -> [ProjectToolEdit] {
        try batch.map { item in
            guard let file = offer.files.first(where: { $0.target.path.value.utf8.elementsEqual(item.name.utf8) }),
                  let text = file.original, let expected = item.before, text.utf8.elementsEqual(expected.utf8),
                  let after = item.after else { throw ProjectIO.changed }
            let input = ProjectEditInput(id: item.id, kind: .modify, name: item.name, text: after)
            return ProjectToolEdit(input: input, offered: file.target, destination: nil)
        }
    }
}
