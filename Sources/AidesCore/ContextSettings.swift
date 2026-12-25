import Foundation

public enum MemoryStatus: String, Codable, Sendable { case candidate, confirmed, superseded }
public enum NoteType: String, Codable, Sendable { case instruction, fact, goal, decision }

public struct ContextNote: Codable, Identifiable, Sendable {
    public var id: UUID
    public var scope: ContextScope
    public var type: NoteType
    public var topic: String
    public var value: String
    public var status: MemoryStatus
    public var source: UUID?
    public var automatic = false
    public var eligible = false
    public var version = 0
    package var generation: UUID? = UUID()
    public var revision = 0
    public var updated = Date()
    public var expires: Date?
    public var replaces: UUID?

    public init(scope: ContextScope, type: NoteType = .fact, topic: String = "", value: String, source: UUID? = nil) {
        id = UUID()
        self.scope = scope
        self.type = type
        self.topic = topic
        self.value = value
        self.source = source
        status = .confirmed
    }
}

public struct MemorySettings: Codable, Sendable {
    public let revision: Int
    public let notes: [ContextNote]
    public let disabled: Set<ContextScope>
    public var refinementModelID: UUID?
    public init(revision: Int, notes: [ContextNote], disabled: Set<ContextScope>) {
        self.revision = revision
        self.notes = notes
        self.disabled = disabled
    }
}

public enum MemoryChange: Codable, Sendable {
    case save(ContextNote)
    case forget(UUID)
    case automatic(ContextScope, Bool)
    case refinement(UUID?)
}

public struct MemoryEdit: Codable, Sendable {
    public let revision: Int
    public let change: MemoryChange
    public init(_ revision: Int, _ change: MemoryChange) {
        self.revision = revision
        self.change = change
    }
}

public struct TurnSelection: Codable, Sendable {
    public var revision: Int
    public var skill: UUID?
    public var reference: UUID?
    public var record: UUID?
    public var approveRecord: Bool?
    public var documents: [UUID] = []
    public var approved: [UUID] = []
    public var lookup = false
    public var approvePreference: Bool?
    public var preferenceRevision: Int?
    public var modelID: UUID?
    public var connectionID: UUID?
    public var credentialRevision: Int?
    public init(revision: Int) { self.revision = revision }
}

public struct TurnOption: Codable, Sendable, Identifiable {
    public let id: UUID
    public let kind: ContextKind
    public let label: String
    public let preview: String
    public let eligible: Bool
    /// A page can offer a specific document revision for a single turn. A
    /// missing value on older hosts never confirms a versioned page request.
    public let version: Int?
    public init(_ id: UUID, _ kind: ContextKind, _ label: String, _ preview: String, eligible: Bool, version: Int? = nil) {
        self.id = id
        self.kind = kind
        self.label = label
        self.preview = preview
        self.eligible = eligible
        self.version = version
    }
}

public struct OptionsRequest: Codable, Sendable {
    public let id: UUID
    public let area: UUID?
    public let project: UUID?
    public init(_ chat: Chat) {
        id = chat.id
        area = chat.areaID
        project = chat.projectID
    }
}

/// An unavailable connection is explanatory UI metadata, never an option,
/// model instruction, approval or substitute for the original binding.
public struct AccountAccessIssue: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public let workspace: UUID
    public let connection: UUID
    public let label: String
    public let status: AccountConnectionStatus
    public let credentialIssue: AccountCredentialIssue?

    public init(id: UUID, workspace: UUID, connection: UUID, label: String, status: AccountConnectionStatus,
                credentialIssue: AccountCredentialIssue? = nil) {
        self.id = id
        self.workspace = workspace
        self.connection = connection
        self.label = label
        self.status = status
        self.credentialIssue = credentialIssue
    }
}

public struct ContextOptions: Codable, Sendable {
    public let revision: Int
    public let items: [TurnOption]
    public let unavailableAccounts: [AccountAccessIssue]?
    public init(revision: Int, items: [TurnOption], unavailableAccounts: [AccountAccessIssue]? = nil) {
        self.unavailableAccounts = unavailableAccounts
        self.revision = revision
        self.items = items
    }
}

public struct ContextEvidence: Codable, Sendable {
    public let text: String
    public init(_ text: String) { self.text = text }
}
