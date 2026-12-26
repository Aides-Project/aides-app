import Foundation

/// User-supplied metadata. Categories and estimated dates never authorize access.
public enum AccountCategory: String, Codable, Sendable, CaseIterable {
    case personal, education, work, other
}

public enum AccountConnectionStatus: String, Codable, Sendable {
    case active, paused, reauthorizationRequired, disconnected
}

/// Optional presentation detail. Never used to infer authorization or expiry
/// from a user-entered reminder date. Old peers only send the lifecycle status.
public enum AccountCredentialIssue: String, Codable, Sendable {
    case expired, notConfigured, credentialUnavailable
}

/// A management-only projection for the authenticated workspace. Deliberately
/// excludes provider subject IDs, registration metadata and resource paths.
public struct WorkspaceAccountDirectory: Codable, Hashable, Sendable {
    public let workspaceID: UUID
    public let revision: Int
    public let accounts: [WorkspaceAccountSummary]

    public init(workspaceID: UUID, revision: Int, accounts: [WorkspaceAccountSummary]) {
        self.workspaceID = workspaceID
        self.revision = revision
        self.accounts = accounts
    }
}

public struct WorkspaceAccountSummary: Codable, Hashable, Sendable, Identifiable {
    public let id: UUID
    public let provider: String
    public let name: String
    public let paused: Bool
    public let category: AccountCategory?
    public let expectedExpiry: String?
    public let reminderEnabled: Bool
    public let connections: [AccountConnectionSummary]

    public init(id: UUID, provider: String, name: String, paused: Bool, category: AccountCategory?,
                expectedExpiry: String?, reminderEnabled: Bool, connections: [AccountConnectionSummary]) {
        self.id = id
        self.provider = provider
        self.name = name
        self.paused = paused
        self.category = category
        self.expectedExpiry = expectedExpiry
        self.reminderEnabled = reminderEnabled
        self.connections = connections
    }
}

public struct AccountConnectionSummary: Codable, Hashable, Sendable, Identifiable {
    public let id: UUID
    public let installation: UUID
    public let component: String
    public let entry: String
    public let declaration: String
    public let method: String
    public let name: String
    public let scopes: [String]
    public let owner: UUID?
    /// The individual intent survives pausing and resuming the parent account.
    public let paused: Bool
    public let status: AccountConnectionStatus
    public let bindings: [AccountBindingSummary]
    public let canReauthorize: Bool
    public let pendingRecovery: Bool
    public let credentialIssue: AccountCredentialIssue?
    /// Absent on older peers. Never exposes the server's local directory proof.
    public let custodyUnavailable: Bool?

    public init(id: UUID, installation: UUID, component: String, entry: String, declaration: String,
                method: String, name: String, scopes: [String], owner: UUID?, paused: Bool,
                status: AccountConnectionStatus, bindings: [AccountBindingSummary],
                canReauthorize: Bool = false, pendingRecovery: Bool = false, credentialIssue: AccountCredentialIssue? = nil,
                custodyUnavailable: Bool? = nil) {
        self.id = id
        self.installation = installation
        self.component = component
        self.entry = entry
        self.declaration = declaration
        self.method = method
        self.name = name
        self.scopes = scopes
        self.owner = owner
        self.paused = paused
        self.status = status
        self.bindings = bindings
        self.canReauthorize = canReauthorize
        self.pendingRecovery = pendingRecovery
        self.credentialIssue = credentialIssue
        self.custodyUnavailable = custodyUnavailable
    }
}

public struct AccountBindingSummary: Codable, Hashable, Sendable, Identifiable {
    public let id: UUID
    public let area: UUID
    public let areaName: String
    public let enabled: Bool
    public let rules: [UUID]
    public let name: String
    public let operations: [String]
    public let ruleNames: [String]

    public init(id: UUID, area: UUID, areaName: String, enabled: Bool, rules: [UUID], name: String,
                operations: [String], ruleNames: [String]) {
        self.id = id
        self.area = area
        self.areaName = areaName
        self.enabled = enabled
        self.rules = rules
        self.name = name
        self.operations = operations
        self.ruleNames = ruleNames
    }
}
