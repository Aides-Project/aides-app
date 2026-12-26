import Foundation

public struct ProjectEditStep: Codable, Hashable, Sendable {
    public let planID: UUID
    public let itemID: UUID

    package init(planID: UUID, itemID: UUID) {
        self.planID = planID
        self.itemID = itemID
    }
}

/// Opaque receipt references for explicit review only. No path, file identity
/// or authorization from the host's private journal crosses the wire.
public struct ProjectEditContinuation: Codable, Equatable, Sendable {
    public let from: ProjectEditStep
    public let to: ProjectEditStep

    package init(from: ProjectEditStep, to: ProjectEditStep) {
        self.from = from
        self.to = to
    }
}

public struct ProjectEditChain: Identifiable, Equatable, Sendable {
    public let id: String
    public let steps: [ProjectEditStep]
    public let name: String
    public let additions: Int
    public let deletions: Int
    public let replacedRange: Bool
}

extension ProjectEditHistory {
    /// Net changes from the first approved input to the final readback. A
    /// missing receipt, older host or broken link starts a separate segment.
    public var chains: [ProjectEditChain] {
        var previous = [ProjectEditStep: ProjectEditStep]()
        for link in continuations ?? [] { previous[link.to] = link.from }
        var ends = [ProjectEditStep: Int]()
        var groups = [(steps: [ProjectEditStep], first: ProjectEditItem, last: ProjectEditItem)]()
        for plan in plans {
            for item in plan.items where item.status == .verified {
                let step = ProjectEditStep(planID: plan.id, itemID: item.id)
                if let prior = previous[step], let index = ends[prior],
                   groups[index].last.isPredecessor(of: item, in: plan, after: prior) {
                    ends[prior] = nil
                    groups[index].steps.append(step)
                    groups[index].last = item
                    ends[step] = index
                } else {
                    ends[step] = groups.count
                    groups.append(([step], item, item))
                }
            }
        }
        return groups.map { steps, first, last in
            let diff = ProjectLineDiff(before: first.before, after: last.after, includeRows: false)
            return ProjectEditChain(id: steps[0].planID.uuidString + ":" + steps[0].itemID.uuidString,
                                    steps: steps, name: last.destination ?? last.name, additions: diff.added,
                                    deletions: diff.removed, replacedRange: diff.replacedRange)
        }
    }
}

private extension ProjectEditItem {
    func isPredecessor(of next: Self, in plan: ProjectEditPlan, after previous: ProjectEditStep) -> Bool {
        guard previous.planID != plan.id, (destination ?? name) == next.name,
              afterDigest == next.beforeDigest, afterBytes == next.beforeBytes else { return false }
        if kind == .delete {
            return next.kind == .create && plan.undoOf == previous.planID && next.id == previous.itemID
        }
        return next.kind != .create && afterDigest != nil
    }
}
