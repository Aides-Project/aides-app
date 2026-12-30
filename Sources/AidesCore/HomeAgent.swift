import Foundation

/// Only the requesting device's projection crosses this boundary. The host
/// keeps the underlying references, deadlines and delivery receipts private.
package struct HomeAgentSettings: Codable, Equatable, Sendable {
    package var enabled = true
    package var pausedUntil: Date?
    package var modelID: UUID?
    package var suggestions = true
    package var notifications = false
    package var muted: Set<HomeAgentItem.Kind> = []
    package var version = 0
    package init() {}
}

package struct HomeAgentItem: Codable, Equatable, Sendable, Identifiable {
    package enum Kind: String, CaseIterable, Codable, Sendable {
        case approval, waiting, connection, meeting, automation, dependency
    }
    package let id: String
    package let version: String
    package let kind: Kind
    package var chatID: UUID?
    package var taskID: UUID?
    package var areaID: UUID?
    package var projectID: UUID?
    package var pageID: UUID?
    package var receiptID: UUID?
    package var connectionID: UUID?
    package var followUntil: Date?
    package var snoozedUntil: Date?
    package var sourceNames: [String] = []
    package var count = 1
    package var blockedCount = 0
    /// Optional navigation only. Recheck both the parent and pending
    /// message before use. This never authorizes changing either task.
    package var queuedMessageID: UUID?
    package var interrupted: Bool?
    package var expiresAt: Date?
    /// Older hosts supply only the reminder cutoff. It may also reflect
    /// an event start or a grant ending before the underlying approval.
    package var expiresWithApproval: Bool?
    package var eventDate: Date?
    package var previousEventDate: Date?
    package var isRead = false
    package var suggested = false
    package var eligible = false
    package var notificationClaimedHere = false
    package init(id: String, version: String, kind: Kind) {
        self.id = id
        self.version = version
        self.kind = kind
    }
}

/// A navigation reference. The label and permission are always resolved
/// against the current workspace before opening the original user turn.
package struct HomeAgentTaskReference: Codable, Equatable, Sendable, Identifiable {
    package var id: UUID { taskID }
    package let chatID: UUID
    package let taskID: UUID
    package let messageID: UUID
    package let version: String
    package init(chatID: UUID, taskID: UUID, messageID: UUID, version: String) {
        self.chatID = chatID
        self.taskID = taskID
        self.messageID = messageID
        self.version = version
    }
}

/// Ephemeral, device-scoped navigation metadata. Neither the Home prompt
/// nor its answer is part of a follow-up submission.
package struct HomeTaskContinuation: Codable, Equatable, Sendable {
    package let conversationID: UUID
    package let task: HomeAgentTaskReference
    package let viewer: UUID
    package let origin: UUID
    package let attemptID: UUID

    package init(conversationID: UUID, task: HomeAgentTaskReference, viewer: UUID, origin: UUID, attemptID: UUID) {
        self.conversationID = conversationID
        self.task = task
        self.viewer = viewer
        self.origin = origin
        self.attemptID = attemptID
    }
}

/// Dedicated local conversations are separate from ordinary chat and its
/// history. A bound conversation is visible only while its exact source is.
package struct HomeAgentConversation: Codable, Equatable, Sendable, Identifiable {
    package struct Turn: Codable, Equatable, Sendable {
        package let question: String
        package let answer: String
        package var tasks: [HomeAgentTaskReference]?
        package var itemVersions: [String]?
        /// A display hint resolved by the host at read time. These are
        /// historical status rows, never authority to open an old revision.
        package var updatedTaskIDs: Set<UUID>?
        package var omittedHistory: Bool?
        /// Echo of the explicitly accepted operation, including the submitted revision.
        package var scopeQuery: HomeScopeQuery?
        package init(question: String, answer: String) {
            self.question = question
            self.answer = answer
        }
    }
    package let id: UUID
    package var itemID: String?
    package var itemVersion: String?
    package var turns: [Turn] = []
    package var archived = false
    package init(id: UUID = UUID()) { self.id = id }
}

/// Ephemeral, revalidated choices for the last unresolved question.
/// No task evidence, permission or model input travels in this payload.
package struct HomeScopeCorrection: Codable, Equatable, Sendable {
    package enum Choice: Codable, Equatable, Hashable, Sendable {
        case pending, unrestricted, device(UUID)
    }

    package struct Device: Codable, Equatable, Sendable, Identifiable {
        package let id: UUID
        package let name: String
        package init(id: UUID, name: String) {
            self.id = id
            self.name = name
        }
    }

    package struct Edit: Codable, Equatable, Sendable {
        package let revision: Int
        package let turn: Int
        // Device aliases have their own revision. Echo this host-provided
        // version of the visible choices even if the workspace is unchanged.
        package var devicesVersion: String?
        package var origin: Choice
        package var target: Choice
        package init(revision: Int, turn: Int, origin: Choice, target: Choice) {
            self.revision = revision
            self.turn = turn
            self.origin = origin
            self.target = target
        }
    }

    package let title: String?
    package let statuses: [WorkStatus]
    package let devices: [Device]
    package let initial: Edit
    package init(title: String?, statuses: [WorkStatus], devices: [Device], initial: Edit) {
        self.title = title
        self.statuses = statuses
        self.devices = devices
        self.initial = initial
    }
}

package struct HomeAgentSnapshot: Codable, Equatable, Sendable {
    package let workspaceID: UUID
    package let revision: Int
    package var settings = HomeAgentSettings()
    package var items: [HomeAgentItem] = []
    package var snoozed: [HomeAgentItem] = []
    package var conversations: [HomeAgentConversation] = []
    package var modelAvailable = false
    /// Presence of the version is how clients discover the explicit list command.
    package var scopeQueryVersion: Int?
    package var nextScopeTurns: [UUID: Int]?
    package var scopeCorrections: [UUID: HomeScopeCorrection]?
    package var continuations: [HomeTaskContinuation]?
    package var research: [HomeResearchSummary]?
    package var researchComparison: Bool?
    package var researchSubagentVersion: Int?
    package var researchSeparateChecks: Bool?
    package init(workspaceID: UUID, revision: Int) {
        self.workspaceID = workspaceID
        self.revision = revision
    }
}

/// A list request is independent of the question text. The host owns the
/// cursor and checks both the displayed turn and the snapshot revision.
package enum HomeScopeQuery: Codable, Equatable, Sendable {
    case start(status: WorkStatus, revision: Int)
    case more(turn: Int, revision: Int)
}

package struct HomeAgentAction: Codable, Sendable {
    package var inputPolicyVersion: Int? = AppState.currentInputPolicy
    package enum Action: String, Codable, Sendable {
        case read, openTask, snooze, resume, follow, unfollow, dismiss, open, claim, delivered, failed, ask, archive, delete, settings, clear
    }
    package let workspaceID: UUID
    package let action: Action
    package var itemID: String?
    package var version: String?
    package var until: Date?
    package var settings: HomeAgentSettings?
    package var conversationID: UUID?
    package var task: HomeAgentTaskReference?
    package var question: String?
    package var language: String?
    package var scopeEdit: HomeScopeCorrection.Edit?
    package var scopeQuery: HomeScopeQuery?
    package init(workspaceID: UUID, action: Action, item: HomeAgentItem? = nil) {
        self.workspaceID = workspaceID
        self.action = action
        itemID = item?.id
        version = item?.version
    }
}

package struct HomeAgentClaim: Codable, Sendable {
    package let granted: Bool
    package init(granted: Bool) { self.granted = granted }
}
