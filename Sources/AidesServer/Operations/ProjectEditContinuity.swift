import AidesCore
import Foundation

extension ProjectEditHistory {
    /// Called only on already reauthorized records for the requested run.
    /// Equal filenames or even equal bytes do not establish version lineage.
    static func verified(_ records: [ProjectEditRecord]) -> Self {
        var history = Self(plans: records.map(\.plan))
        var links = [ProjectEditContinuation]()
        let scopes = Dictionary(grouping: records, by: { $0.plan.id })
        var outputs = [String: (ProjectEditStep, ComponentFilePin)]()
        var removed = Set<ProjectEditStep>()
        for record in records {
            let plan = record.plan
            for item in plan.items where item.status == .verified {
                guard let receipt = record.results[item.id], receipt.status == .verified else { continue }
                let step = ProjectEditStep(planID: plan.id, itemID: item.id)
                if let before = record.pins[item.id], let key = before.version,
                   let (previous, output) = outputs.removeValue(forKey: key),
                   let scope = scopes[previous.planID], scope.count == 1,
                   record.hasSameEditScope(as: scope[0]),
                   output.identity == before.identity, output.root.path == before.root.path,
                   output.name == before.name, output.size == before.size {
                    links.append(.init(from: previous, to: step))
                } else if item.kind == .create, let original = plan.undoOf {
                    // A restoration consumed its original, verified recovery
                    // object. An unrelated create at a vacant path never links.
                    let deletion = ProjectEditStep(planID: original, itemID: item.id)
                    if let scope = scopes[original], scope.count == 1, record.hasSameEditScope(as: scope[0]),
                       removed.remove(deletion) != nil {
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

private extension ProjectEditRecord {
    func hasSameEditScope(as other: Self) -> Bool {
        workspace == other.workspace && area == other.area && chat == other.chat && origin == other.origin &&
            plan.run == other.plan.run && plan.project == other.plan.project && plan.device == other.plan.device &&
            binding == other.binding && grant == other.grant && root.identity == other.root.identity &&
            root.root.path.utf8.elementsEqual(other.root.root.path.utf8)
    }
}
