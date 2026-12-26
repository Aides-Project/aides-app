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
