import Foundation

/// Search only on demand. Results are ephemeral and never part of the Home feed.
package struct HomeResearchSourceRequest: Codable, Sendable {
    package let workspaceID: UUID
    package let chatID: UUID
    package let modelID: UUID
    package let query: String

    package init(workspaceID: UUID, chatID: UUID, modelID: UUID, query: String) {
        self.workspaceID = workspaceID
        self.chatID = chatID
        self.modelID = modelID
        self.query = query
    }
}

package struct HomeResearchMaterial: Codable, Equatable, Sendable {
    package let source: WorkspaceSource
    package let title: String
    package let text: String

    package init(source: WorkspaceSource, title: String, text: String) {
        self.source = source
        self.title = title
        self.text = text
    }
}

/// Bound to one comparison and included in its review digest. These are
/// ceilings for the entire task, including planning, not per-source budgets.
package struct HomeSubagentConsent: Codable, Equatable, Sendable {
    package static let v2 = HomeSubagentConsent(version: 2, maximumChildren: 2, additionalRequests: 3)
    package var supportsChecks: Bool { self == .v1 || self == .v2 }
    package static let v1 = HomeSubagentConsent(version: 1, maximumChildren: 2, additionalRequests: 3)

    package let version: Int
    package let maximumChildren: Int
    package let additionalRequests: Int

    package init(version: Int, maximumChildren: Int, additionalRequests: Int) {
        self.version = version
        self.maximumChildren = maximumChildren
        self.additionalRequests = additionalRequests
    }
}

/// Comparisons carry ordered, signed locations, never client-provided excerpts.
package struct HomeResearchProposal: Codable, Equatable, Sendable {
    package var inputPolicyVersion: Int? = AppState.currentInputPolicy
    package let workspaceID: UUID
    package let requestID: UUID
    package let chatID: UUID
    package let modelID: UUID
    package let question: String
    package let sources: [WorkspaceSource]?
    package let subagents: HomeSubagentConsent?
    package let delivery: ComparisonDelivery?

    package init(workspaceID: UUID, requestID: UUID, chatID: UUID,
                 modelID: UUID, question: String, sources: [WorkspaceSource]? = nil,
                 subagents: HomeSubagentConsent? = nil, delivery: ComparisonDelivery? = nil) {
        self.workspaceID = workspaceID
        self.requestID = requestID
        self.chatID = chatID
        self.modelID = modelID
        self.question = question
        self.sources = sources
        self.subagents = subagents
        self.delivery = delivery
    }
}

package struct HomeResearchReview: Codable, Equatable, Sendable {
    package let proposal: HomeResearchProposal
    package let token: UUID
    package let chatTitle: String
    package let route: ChatModelRoute
    package let contextRevision: Int
    package let preferenceRevision: Int
    package let materials: [HomeResearchMaterial]?

    package init(proposal: HomeResearchProposal, token: UUID, chatTitle: String,
                 route: ChatModelRoute, contextRevision: Int, preferenceRevision: Int,
                 materials: [HomeResearchMaterial]? = nil) {
        self.proposal = proposal
        self.token = token
        self.chatTitle = chatTitle
        self.route = route
        self.contextRevision = contextRevision
        self.preferenceRevision = preferenceRevision
        self.materials = materials
    }
}

package struct HomeResearchReference: Codable, Equatable, Sendable {
    package let workspaceID: UUID
    package let taskID: UUID
    package let requestID: UUID

    package init(workspaceID: UUID, taskID: UUID, requestID: UUID) {
        self.workspaceID = workspaceID
        self.taskID = taskID
        self.requestID = requestID
    }
}

package struct HomeResearchSummary: Identifiable, Codable, Equatable, Sendable {
    package var id: UUID { reference.taskID }
    package var canCancel: Bool { !status.isTerminal }
    package let reference: HomeResearchReference
    package let chatID: UUID
    package let chatTitle: String
    package let questionTitle: String
    package let inputMessageID: UUID
    package let route: ChatModelRoute
    package let contextRevision: Int
    package let status: WorkStatus
    package let dispatched: Bool
    package let outcomeUnknown: Bool?
    package let updatedAt: Date
    package let subagents: HomeSubagentConsent?
    package let requestsSent: Int?

    package init(reference: HomeResearchReference, chatID: UUID, chatTitle: String,
                 inputMessageID: UUID, route: ChatModelRoute, contextRevision: Int,
                 status: WorkStatus, dispatched: Bool, updatedAt: Date, questionTitle: String = "",
                 outcomeUnknown: Bool? = nil, subagents: HomeSubagentConsent? = nil, requestsSent: Int? = nil) {
        self.questionTitle = questionTitle
        self.reference = reference
        self.chatID = chatID
        self.chatTitle = chatTitle
        self.inputMessageID = inputMessageID
        self.route = route
        self.contextRevision = contextRevision
        self.status = status
        self.dispatched = dispatched
        self.outcomeUnknown = outcomeUnknown
        self.updatedAt = updatedAt
        self.subagents = subagents
        self.requestsSent = requestsSent
    }
}

/// The host verifies receipt identity and verbatim excerpts, never the
/// accuracy of a model's conclusion. Older hosts omit this field.
package enum HomeComparisonRecord: String, Codable, Sendable {
    case direct, solo, firstOnly, secondOnly, both, noneReturned
}

package struct HomeResearchDetail: Codable, Equatable, Sendable {
    package let summary: HomeResearchSummary
    package let question: String
    package let answer: String?
    package var comparisonRecord: HomeComparisonRecord?
    package let materials: [HomeResearchMaterial]?

    package init(summary: HomeResearchSummary, question: String, answer: String?,
                 materials: [HomeResearchMaterial]? = nil) {
        self.summary = summary
        self.question = question
        self.answer = answer
        self.materials = materials
    }
}
