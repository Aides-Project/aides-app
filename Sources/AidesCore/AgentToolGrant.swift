import Foundation

/// Display identity and protocol version. This value never authorizes execution.
package struct AgentToolOffer: Codable, Sendable, Equatable {
    package static let currentVersion = 2
    package let version: Int
    package let host: UUID
    package let account: String
    package let searchProvider: String
    package let workspace: UUID

    package init(host: UUID, account: String, searchProvider: String, workspace: UUID) {
        version = Self.currentVersion
        self.host = host
        self.account = account
        self.searchProvider = searchProvider
        self.workspace = workspace
    }
}

package struct AgentToolGrant: Codable, Sendable, Equatable {
    package let offer: AgentToolOffer
    package var web: Bool
    package var terminal: Bool

    /// A nil version is the original six-action contract, including on a
    /// newer host. A separate route prevents older hosts from ignoring v2.
    package let terminalVersion: Int?
    package var validToolVersion: Bool { terminalVersion == nil || (terminal && terminalVersion == 2) }
    package var maxSteps: Int { terminal && terminalVersion == 2 ? 24 : 6 }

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

    package init(task: UUID, action: String, value: String, offset: Int?, session: String? = nil, offer: AgentToolOffer, modelID: UUID) {
        id = UUID()
        self.task = task
        self.action = action
        self.value = value
        self.offset = offset
        self.session = session
        self.offer = offer
        self.modelID = modelID
    }
}

package struct AgentActionReviewState: Codable, Sendable {
    package let pending: AgentActionPrompt?
    package init(pending: AgentActionPrompt?) { self.pending = pending }
}
