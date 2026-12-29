import Foundation

/// The separate composer accepts a standalone question. The wire format has no
/// Home transcript, source selection, action or model proposal to forward.
package struct HomeResearchProposal: Codable, Equatable, Sendable {
    package let workspaceID: UUID
    package let requestID: UUID
    package let chatID: UUID
    package let modelID: UUID
    package let question: String

    package init(workspaceID: UUID, requestID: UUID, chatID: UUID,
                 modelID: UUID, question: String) {
        self.workspaceID = workspaceID
        self.requestID = requestID
        self.chatID = chatID
        self.modelID = modelID
        self.question = question
    }
}

package struct HomeResearchReview: Codable, Equatable, Sendable {
    package let proposal: HomeResearchProposal
    package let token: UUID
    package let chatTitle: String
    package let route: ChatModelRoute
    package let contextRevision: Int
    package let preferenceRevision: Int

    package init(proposal: HomeResearchProposal, token: UUID, chatTitle: String,
                 route: ChatModelRoute, contextRevision: Int, preferenceRevision: Int) {
        self.proposal = proposal
        self.token = token
        self.chatTitle = chatTitle
        self.route = route
        self.contextRevision = contextRevision
        self.preferenceRevision = preferenceRevision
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

    package init(reference: HomeResearchReference, chatID: UUID, chatTitle: String,
                 inputMessageID: UUID, route: ChatModelRoute, contextRevision: Int,
                 status: WorkStatus, dispatched: Bool, updatedAt: Date, questionTitle: String = "",
                 outcomeUnknown: Bool? = nil) {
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
    }
}

package struct HomeResearchDetail: Codable, Equatable, Sendable {
    package let summary: HomeResearchSummary
    package let question: String
    package let answer: String?

    package init(summary: HomeResearchSummary, question: String, answer: String?) {
        self.summary = summary
        self.question = question
        self.answer = answer
    }
}
