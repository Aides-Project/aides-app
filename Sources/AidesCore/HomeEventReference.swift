import Foundation

/// Only present on a live, explicitly opened review. Selecting an event
/// changes the relationship, never the operation's payload or approval.
package struct HomeEventReference: Codable, Equatable, Sendable {
    package let workspace: UUID
    package let task: UUID
    package let receipt: UUID
    package let digest: String
    package let sequence: Int
    package let linked: UUID?
    package let eventVersion: Int?
    package let startsAt: Date?

    package init(workspace: UUID, task: UUID, receipt: UUID, digest: String, sequence: Int,
                 linked: UUID?, eventVersion: Int?, startsAt: Date?) {
        self.workspace = workspace
        self.task = task
        self.receipt = receipt
        self.digest = digest
        self.sequence = sequence
        self.linked = linked
        self.eventVersion = eventVersion
        self.startsAt = startsAt
    }
}

package struct HomeEventSearch: Codable, Sendable {
    package let target: HomeEventReference
    package let query: String
    package let cursor: String?
    package init(target: HomeEventReference, query: String, cursor: String? = nil) {
        self.target = target
        self.query = query
        self.cursor = cursor
    }
}

package struct HomeEventChoice: Codable, Sendable {
    package let source: WorkspaceSource
    package let title: String
    package let calendar: String
    package let startsAt: Date
    package init(source: WorkspaceSource, title: String, calendar: String, startsAt: Date) {
        self.source = source
        self.title = title
        self.calendar = calendar
        self.startsAt = startsAt
    }
}

package struct HomeEventPage: Codable, Sendable {
    package let events: [HomeEventChoice]
    package let nextCursor: String?
    package init(events: [HomeEventChoice], nextCursor: String?) {
        self.events = events
        self.nextCursor = nextCursor
    }
}

package struct HomeEventChange: Codable, Sendable {
    package enum Change: Codable, Sendable {
        case link(WorkspaceSource)
        case unlink
    }

    package let target: HomeEventReference
    package let change: Change
    package init(target: HomeEventReference, change: Change) {
        self.target = target
        self.change = change
    }
}
