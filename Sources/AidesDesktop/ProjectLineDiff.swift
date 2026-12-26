import AidesCore
import Foundation

struct ProjectEditSelection: Equatable {
    private(set) var ids = Set<UUID>()

    mutating func set(_ item: ProjectEditItem, accepted: Bool) {
        guard item.status == .pending else { return }
        if accepted { ids.insert(item.id) } else { ids.remove(item.id) }
    }

    mutating func all(in plan: ProjectEditPlan, accepted: Bool) {
        ids = accepted ? Set(plan.items.filter { $0.status == .pending }.map(\.id)) : []
    }

    func decision(for plan: ProjectEditPlan, at now: Date) -> ProjectEditDecision? {
        let available = plan.items.filter { $0.status == .pending }.map(\.id)
        guard !available.isEmpty, plan.sequence == 1, now < min(plan.expires, plan.recoveryExpires),
              ids.isSubset(of: available) else { return nil }
        return ProjectEditDecision(id: plan.id, fingerprint: plan.fingerprint, sequence: plan.sequence,
                                   selected: available.filter(ids.contains))
    }
}
