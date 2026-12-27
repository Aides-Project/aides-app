import Foundation

/// Ephemeral, workspace task questions. These are never included in AppState,
/// task history, model context or component payloads.
package struct ServiceApprovalChoice: Codable, Equatable, Sendable, Identifiable {
    package let id: String
    package let label: String
    package let persistent: Bool
    package let denies: Bool

    package init(id: String, label: String, persistent: Bool, denies: Bool) {
        self.id = id
        self.label = label
        self.persistent = persistent
        self.denies = denies
    }
}

package struct ServiceApprovalPrompt: Codable, Equatable, Sendable, Identifiable {
    package let id: UUID
    package let operationID: UUID
    package let provider: String
    package let account: String
    package let tool: String
    package let message: String
    package let question: String
    package let choices: [ServiceApprovalChoice]
    package let expiresAt: Date
    /// Only for the authenticated, local Gmail review. The body and original
    /// remain in the existing message exactly once. Older hosts omit this.
    package let gmailBodyBytes: Int?

    package init(id: UUID, operationID: UUID, provider: String, account: String, tool: String,
                 message: String, question: String, choices: [ServiceApprovalChoice], expiresAt: Date, gmailBodyBytes: Int? = nil) {
        self.id = id
        self.operationID = operationID
        self.provider = provider
        self.account = account
        self.tool = tool
        self.message = message
        self.question = question
        self.choices = choices
        self.expiresAt = expiresAt
        self.gmailBodyBytes = gmailBodyBytes
    }
}

package struct ServiceApprovalState: Codable, Equatable, Sendable {
    package let prompt: ServiceApprovalPrompt?
    package var promptID: UUID?
    package var operationID: UUID?
    package var originDevice: UUID?
    package var executionDevice: UUID?
    package var approver: UUID?
    package init(prompt: ServiceApprovalPrompt?) { self.prompt = prompt }
}

package struct ServiceApprovalAnswer: Codable, Equatable, Sendable {
    package let id: UUID
    package let operationID: UUID
    package let choice: String?
    package init(id: UUID, operationID: UUID, choice: String?) {
        self.id = id
        self.operationID = operationID
        self.choice = choice
    }
}
