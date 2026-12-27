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
        let scopes = Dictionary(grouping: plans, by: \.id)
        let links = continuations ?? []
        let inputs = Dictionary(grouping: links, by: \.to)
        let outputs = Dictionary(grouping: links, by: \.from)
        for link in links {
            guard inputs[link.to]?.count == 1, outputs[link.from]?.count == 1,
                  let from = scopes[link.from.planID], let to = scopes[link.to.planID],
                  from.count == 1, to.count == 1,
                  from[0].run == to[0].run, from[0].project == to[0].project, from[0].device == to[0].device
            else { continue }
            previous[link.to] = link.from
        }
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

extension ProjectEditItem {
    /// Necessary for a continuation, never sufficient without host evidence.
    package func feeds(_ next: Self) -> Bool {
        guard status == .verified, next.status == .verified, next.kind != .create,
              (destination ?? name).utf8.elementsEqual(next.name.utf8),
              afterDigest != nil, afterDigest == next.beforeDigest, afterBytes == next.beforeBytes,
              let after, let input = next.before, after.utf8.count == afterBytes else { return false }
        return after.utf8.elementsEqual(input.utf8)
    }

    fileprivate func isPredecessor(of next: Self, in plan: ProjectEditPlan, after previous: ProjectEditStep) -> Bool {
        guard previous.planID != plan.id, (destination ?? name) == next.name,
              afterDigest == next.beforeDigest, afterBytes == next.beforeBytes else { return false }
        if kind == .delete {
            return next.kind == .create && plan.undoOf == previous.planID && next.id == previous.itemID
        }
        return feeds(next)
    }
}
