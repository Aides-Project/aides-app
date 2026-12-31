import Foundation

/// Display identity and protocol version. This value never authorizes execution.
package struct AgentToolOffer: Codable, Sendable, Equatable {
    package static let currentVersion = 4
    package let version: Int
    package let host: UUID
    package let account: String
    package let searchProvider: String
    package let workspace: UUID
    package let executionRevision: UUID?

    package init(host: UUID, account: String, searchProvider: String, workspace: UUID, executionRevision: UUID? = nil) {
        version = Self.currentVersion
        self.host = host
        self.account = account
        self.searchProvider = searchProvider
        self.workspace = workspace
        self.executionRevision = executionRevision
    }
}

package struct AgentToolGrant: Codable, Sendable, Equatable {
    package let offer: AgentToolOffer
    package var web: Bool
    package var terminal: Bool

    /// Version of PTY operations, independent of the overall turn budget.
    package let terminalVersion: Int?
    package var validToolVersion: Bool { terminalVersion == nil || (terminal && terminalVersion == 2) }
    package var maxSteps: Int? {
        offer.version == AgentToolOffer.currentVersion ? nil : (terminal && terminalVersion == 2 ? 24 : 6)
    }

    package init(offer: AgentToolOffer, web: Bool, terminal: Bool, terminalVersion: Int? = nil) {
        self.terminalVersion = terminalVersion
        self.offer = offer
        self.web = web
        self.terminal = terminal
    }
}

/// One host-generated action. The client can only approve or decline its ID.
package struct AgentActionPrompt: Codable, Sendable, Identifiable, Equatable {
    package let id: UUID
    package let task: UUID
    package let action: String
    package let value: String
    package let offset: Int?
    package let session: String?
    package let offer: AgentToolOffer
    package let modelID: UUID
    package var requester: UUID?
    package let attempt: UUID?

    package init(task: UUID, action: String, value: String, offset: Int?, session: String? = nil, offer: AgentToolOffer,
                 modelID: UUID, requester: UUID? = nil, attempt: UUID? = nil) {
        id = UUID()
        self.task = task
        self.action = action
        self.value = value
        self.offset = offset
        self.session = session
        self.offer = offer
        self.modelID = modelID
        self.requester = requester
        self.attempt = attempt
    }
}

package struct AgentActionReviewState: Codable, Sendable {
    package let pending: AgentActionPrompt?
    package let proof: String?
    package init(pending: AgentActionPrompt?, proof: String? = nil) {
        self.pending = pending
        self.proof = proof
    }
}
