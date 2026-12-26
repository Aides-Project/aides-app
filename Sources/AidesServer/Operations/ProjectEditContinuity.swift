import AidesCore
import Foundation

extension ProjectEditHistory {
    /// Called only on already reauthorized records for the requested run.
    /// Equal filenames or even equal bytes do not establish version lineage.
    static func verified(_ records: [ProjectEditRecord]) -> Self {
        var history = Self(plans: records.map(\.plan))
        var links = [ProjectEditContinuation]()
        var outputs = [String: (ProjectEditStep, ComponentFilePin)]()
        var removed = Set<ProjectEditStep>()
        for record in records {
            let plan = record.plan
            for item in plan.items where item.status == .verified {
                guard let receipt = record.results[item.id], receipt.status == .verified else { continue }
                let step = ProjectEditStep(planID: plan.id, itemID: item.id)
                if let before = record.pins[item.id], let key = before.version,
                   let (previous, output) = outputs.removeValue(forKey: key),
                   output.identity == before.identity, output.root.path == before.root.path,
                   output.name == before.name, output.size == before.size {
                    links.append(.init(from: previous, to: step))
                } else if item.kind == .create, let original = plan.undoOf {
                    // A restoration consumed its original, verified recovery
                    // object. An unrelated create at a vacant path never links.
                    let deletion = ProjectEditStep(planID: original, itemID: item.id)
                    if removed.remove(deletion) != nil {
                        links.append(.init(from: deletion, to: step))
                    }
                }
                if let pin = receipt.pin, let key = pin.version {
                    outputs[key] = (step, pin)
                } else if item.kind == .delete, receipt.recovery != nil {
                    removed.insert(step)
                }
            }
        }
        history.continuations = links.isEmpty ? nil : links
        return history
    }
}
