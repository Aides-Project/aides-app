import Foundation

public enum WorkspaceSourceKind: String, Codable, CaseIterable, Hashable, Sendable {
    case memory, message, record, rule, run, document, file, external
}

/// An address issued by the host, never a grant to read, write or forward.
/// The locator is safe to persist. It carries neither query text nor a preview.
public struct WorkspaceSource: Codable, Hashable, Sendable {
    public let workspace: UUID
    public let area: UUID?
    public let project: UUID?
    public let chat: UUID?
    public let kind: WorkspaceSourceKind
    public let id: UUID
    public let version: Int
    public let position: String
    public let fingerprint: String
    public let binding: UUID?
    public let generation: UUID?
    public let account: UUID?
    public let device: UUID?
    public let localOnly: Bool
    // Part of the authenticated locator. Old decoders drop the flag and
    // consequently cannot validate this as a normal additional reference.
    package var intervalOnly: Bool?
    // Set only on the signed first user message of a reviewed prefix.
    package var confirmedChatStart: Bool?
    public package(set) var signature: String

    public init(workspace: UUID, area: UUID?, project: UUID? = nil, chat: UUID? = nil,
                kind: WorkspaceSourceKind, id: UUID, version: Int, position: String = "",
                fingerprint: String, binding: UUID? = nil, generation: UUID? = nil,
                account: UUID? = nil, device: UUID? = nil, localOnly: Bool = true) {
        self.workspace = workspace
        self.area = area
        self.project = project
        self.chat = chat
        self.kind = kind
        self.id = id
        self.version = version
        self.position = position
        self.fingerprint = fingerprint
        self.binding = binding
        self.generation = generation
        self.account = account
        self.device = device
        self.localOnly = localOnly
        signature = ""
    }

    public var unsigned: Self {
        var copy = self
        copy.signature = ""
        return copy
    }
}

public struct WorkspaceSearchRequest: Codable, Sendable {
    public let workspace: UUID
    public let draft: OptionsRequest
    public let query: String
    public let area: UUID?
    public let kind: WorkspaceSourceKind?
    public let cursor: String?
    public let limit: Int

    public init(workspace: UUID, draft: OptionsRequest, query: String, area: UUID? = nil,
                kind: WorkspaceSourceKind? = nil, cursor: String? = nil, limit: Int = 20) {
        self.workspace = workspace
        self.draft = draft
        self.query = query
        self.area = area
        self.kind = kind
        self.cursor = cursor
        self.limit = limit
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init(workspace: try fields.decode(UUID.self, forKey: .workspace),
                  draft: try fields.decode(OptionsRequest.self, forKey: .draft),
                  query: try fields.decode(String.self, forKey: .query),
                  area: try fields.decodeIfPresent(UUID.self, forKey: .area),
                  kind: try fields.decodeIfPresent(WorkspaceSourceKind.self, forKey: .kind),
                  cursor: try fields.decodeIfPresent(String.self, forKey: .cursor),
                  limit: try fields.decodeIfPresent(Int.self, forKey: .limit) ?? 20)
    }
}

public struct WorkspacePreviewRequest: Codable, Sendable {
    public let draft: OptionsRequest
    public let source: WorkspaceSource

    public init(draft: OptionsRequest, source: WorkspaceSource) {
        self.draft = draft
        self.source = source
    }
}

public struct WorkspaceSearchHit: Codable, Hashable, Identifiable, Sendable {
    public var id: WorkspaceSource { source }
    public let source: WorkspaceSource
    public let title: String
    public let excerpt: String
    /// An offer for this source version. Execution still requires the receiving Area's approval.
    package var areaChangeAction: HandoffNotice.Action?

    public init(source: WorkspaceSource, title: String, excerpt: String) {
        self.source = source
        self.title = title
        self.excerpt = excerpt
    }
}

public struct WorkspaceSearchIssue: Codable, Hashable, Sendable {
    public enum Reason: String, Codable, Hashable, Sendable {
        case offline, unauthorized, unsupported, unavailable, partial
    }

    public let kind: WorkspaceSourceKind
    public let reason: Reason
    public let area: UUID?

    public init(kind: WorkspaceSourceKind, reason: Reason, area: UUID? = nil) {
        self.kind = kind
        self.reason = reason
        self.area = area
    }
}

public struct WorkspaceSearchPage: Codable, Sendable {
    public let hits: [WorkspaceSearchHit]
    public let nextCursor: String?
    public let issues: [WorkspaceSearchIssue]
    public let total: Int

    public init(hits: [WorkspaceSearchHit], nextCursor: String?, issues: [WorkspaceSearchIssue], total: Int) {
        self.hits = hits
        self.nextCursor = nextCursor
        self.issues = issues
        self.total = total
    }
}
