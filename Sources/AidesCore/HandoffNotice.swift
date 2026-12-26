import Foundation

/// Recipient-specific display data. No source locator, action arguments,
/// provider text, file name, authority, or component receipt crosses this boundary.
package struct HandoffNotice: Codable, Equatable, Sendable {
    package enum Status: String, Codable, Sendable {
        case delivered, needsModel, needsAuthorization, awaitingApproval, processing
        case interrupted, completed, declined, cancelled, failed, unknown
    }

    package enum Action: String, Codable, Sendable {
        case shiftEvent, markRead, rename, pauseRule
    }

    package struct Destination: Codable, Equatable, Sendable {
        package let chat: UUID
        package let message: UUID

        package init(chat: UUID, message: UUID) {
            self.chat = chat
            self.message = message
        }
    }

    package let status: Status
    package let incoming: Bool
    package let destination: Destination?
    package let action: Action?
    /// Only an authorized, outstanding target request has a start handle.
    package let pending: UUID?
    package let requiresLocal: Bool

    package init(status: Status, incoming: Bool, destination: Destination? = nil,
                 action: Action? = nil, pending: UUID? = nil, requiresLocal: Bool = false) {
        self.status = status
        self.incoming = incoming
        self.destination = destination
        self.action = action
        self.pending = pending
        self.requiresLocal = requiresLocal
    }
}

package struct HandoffStart: Codable, Sendable {
    package let route: ChatModelRoute
    package let approveCloud: Bool

    package init(route: ChatModelRoute, approveCloud: Bool) {
        self.route = route
        self.approveCloud = approveCloud
    }
}
