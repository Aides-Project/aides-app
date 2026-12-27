import Foundation

package enum ProjectEditRisk: String, Codable, Sendable {
    case ordinary, review, blocked
}

/// A hard limit bounds a single review plan. The smaller unattended allowance
/// covers the entire user request across calls, retries and sub-agents.
package enum ProjectEditBudget {
    package static let directItems = 16
    package static let directFileBytes = ProjectEditChoice.fileLimit
    package static let directTotalBytes = ProjectEditChoice.totalLimit
    package static let hardItems = 64
    package static let hardFileBytes = 1 << 20
    package static let hardTotalBytes = 4 << 20

    package static func classify(_ items: [ProjectEditItem], prior: [ProjectEditItem] = []) -> ProjectEditRisk {
        guard (1...hardItems).contains(items.count) else { return .blocked }
        var seen = [UUID: ProjectEditItem]()
        var needsReview = false
        var bytes = 0
        // Current plan first so a replay still observes the per-plan ceiling.
        for (index, group) in [items, prior].enumerated() {
            for item in group {
                guard (0...hardFileBytes).contains(item.beforeBytes),
                      (0...hardFileBytes).contains(item.afterBytes),
                      item.before.map({ $0.utf8.count == item.beforeBytes }) ?? true,
                      item.after.map({ $0.utf8.count == item.afterBytes }) ?? true else { return .blocked }
                if let original = seen[item.id] {
                    guard index > 0, sameAction(item, original) else { return .blocked }
                    continue
                }
                seen[item.id] = item
                bytes += item.beforeBytes + item.afterBytes
                if index == 0, bytes > hardTotalBytes { return .blocked }
                if item.beforeBytes > directFileBytes || item.afterBytes > directFileBytes ||
                    bytes > directTotalBytes || seen.count > directItems { needsReview = true }
            }
        }
        return needsReview ? .review : .ordinary
    }

    // Receipts and pending plans can differ in status, never in the exact bytes
    // they cover. Reusing an identifier for a different candidate is invalid.
    private static func sameAction(_ lhs: ProjectEditItem, _ rhs: ProjectEditItem) -> Bool {
        var copy = lhs
        copy.status = rhs.status
        copy.reason = rhs.reason
        return copy == rhs && copy.name.utf8.elementsEqual(rhs.name.utf8) &&
            copy.destination.map { Data($0.utf8) } == rhs.destination.map { Data($0.utf8) } &&
            copy.before.map { Data($0.utf8) } == rhs.before.map { Data($0.utf8) } &&
            copy.after.map { Data($0.utf8) } == rhs.after.map { Data($0.utf8) }
    }
}
