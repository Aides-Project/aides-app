import Foundation

/// Reported by the native application, never a grant to an operation.
package enum AppleAccess: String, Codable, Sendable {
    case unknown, notDetermined, denied, restricted, limited, writeOnly, authorized, unavailable
}

package enum AppleSession: String, Codable, Sendable {
    case interactive, locked, headless
}

package struct AppleServiceStatus: Codable, Sendable, Equatable {
    package let profile: String
    package let access: AppleAccess
    package let version: String?
    package let operations: [String]

    package init(profile: String, access: AppleAccess, version: String? = nil, operations: [String] = []) {
        self.profile = profile
        self.access = access
        self.version = version
        self.operations = operations
    }
}

package struct AppleCapabilities: Codable, Sendable, Equatable {
    package let os: String
    package let version: String
    package let session: AppleSession
    package let services: [AppleServiceStatus]

    package init(os: String, version: String, session: AppleSession, services: [AppleServiceStatus]) {
        self.os = os
        self.version = version
        self.session = session
        self.services = services
    }
}

package struct AppleDeviceStatus: Codable, Sendable, Equatable {
    package let device: UUID
    package let capabilities: AppleCapabilities

    package init(device: UUID, capabilities: AppleCapabilities) {
        self.device = device
        self.capabilities = capabilities
    }
}

package struct AppleDiscovery: Codable, Sendable {
    package let workspace: UUID
    package init(workspace: UUID) { self.workspace = workspace }
}

/// Only the gateway or the dedicated native source picker can create this envelope.
/// The resource is opaque outside its owning desktop. No paths or bookmarks.
package struct AppleInvocation: Codable, Sendable, Equatable {
    package let id: UUID
    package let workspace: UUID
    package let origin: UUID
    package let host: UUID?
    package let approver: UUID?
    package let target: UUID
    package let area: UUID
    package let project: UUID?
    package let component: String
    package let installation: UUID
    package let binding: UUID
    package let generation: UUID
    package let resource: String
    package let profile: String
    package let operation: String
    package let input: ComponentJSON
    package let mutation: Bool
    package let authorization: Bool
    package let caller: String

    package init(id: UUID = UUID(), workspace: UUID, origin: UUID, host: UUID?, approver: UUID?,
                 target: UUID, area: UUID, project: UUID?, component: String, installation: UUID,
                 binding: UUID, generation: UUID, resource: String, profile: String, operation: String,
                 input: ComponentJSON, mutation: Bool, authorization: Bool = false, caller: String = "view") {
        self.id = id
        self.workspace = workspace
        self.origin = origin
        self.host = host
        self.approver = approver
        self.target = target
        self.area = area
        self.project = project
        self.component = component
        self.installation = installation
        self.binding = binding
        self.generation = generation
        self.resource = resource
        self.profile = profile
        self.operation = operation
        self.input = input
        self.mutation = mutation
        self.authorization = authorization
        self.caller = caller
    }
}

package enum AppleFailure: String, Error, Codable, Sendable {
    case unsupported, unavailable, offline, locked, headless, unauthorized, revoked
    case cancelled, timeout, unknown, partial, conflict, invalid, tooLarge, busy
}

package struct AppleResult: Codable, Sendable, Equatable {
    package let value: ComponentJSON?
    package let failure: AppleFailure?

    package init(value: ComponentJSON) {
        self.value = value
        failure = nil
    }

    package init(failure: AppleFailure) {
        value = nil
        self.failure = failure
    }
}

/// The server derives device identity from the paired bearer. A session is a
/// short-lived desktop incarnation. A ticket cannot migrate to another one.
package struct AppleBridgeCall: Codable, Sendable {
    package enum Action: String, Codable, Sendable {
        case register, poll, claim, check, complete, disconnect
    }

    package let version: Int
    package let action: Action
    package let workspace: UUID
    package let session: UUID
    package let capabilities: AppleCapabilities?
    package let ticket: UUID?
    package let lease: UUID?
    package let result: AppleResult?

    package init(_ action: Action, workspace: UUID, session: UUID, capabilities: AppleCapabilities? = nil,
                 ticket: UUID? = nil, lease: UUID? = nil, result: AppleResult? = nil) {
        version = 1
        self.action = action
        self.workspace = workspace
        self.session = session
        self.capabilities = capabilities
        self.ticket = ticket
        self.lease = lease
        self.result = result
    }
}

package struct AppleBridgeReply: Codable, Sendable {
    package let ticket: UUID?
    package let lease: UUID?
    package let invocation: AppleInvocation?
    package let expires: Date?

    package init(ticket: UUID? = nil, lease: UUID? = nil, invocation: AppleInvocation? = nil,
                 expires: Date? = nil) {
        self.ticket = ticket
        self.lease = lease
        self.invocation = invocation
        self.expires = expires
    }
}
