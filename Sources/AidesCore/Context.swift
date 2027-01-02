import Foundation

public enum ContextKind: String, Codable, CaseIterable, Sendable {
    case instruction, input, skill, history, memory, reference, progress
}

public enum ContextPurpose: String, Codable, Sendable {
    case reply, lookup, title, summary, extraction, review

    // Reserve room while fitting input. For legacy or fixed-size requests
    // this also remains the generation limit agreed at admission.
    package var outputLimit: Int {
        switch self {
        case .reply: 2048
        case .lookup: 512
        case .title: 64
        case .review: 256
        case .extraction, .summary: 300
        }
    }

    package func inputLimit(contextLength: Int?, local: Bool) -> Int {
        let cap = local ? 65536 : 32768
        let window = max(512, min(contextLength ?? cap, local ? 262144 : cap))
        return window - min(window / 4, outputLimit) - min(512, window / 16)
    }

    /// Only for a confirmed usable subscription window, after account and
    /// recipient checks. Do not infer an API key's window from a model name.
    package func subscriptionInputLimit(confirmedWindow: Int) -> Int {
        let window = min(131_072, max(0, confirmedWindow))
        return max(0, window - outputLimit - 512)
    }

    package static func estimatedCost(_ text: String) -> Int {
        let ascii = text.utf8.reduce(0) { $0 + ($1 < 128 ? 1 : 0) }
        return ascii / 2 + (text.utf8.count - ascii) * 2 / 3 + 16
    }

    public var allowed: Set<ContextKind> {
        switch self {
        case .reply: Set(ContextKind.allCases)
        case .lookup: [.instruction, .input, .progress, .reference, .skill]
        case .title, .review: [.instruction, .input]
        case .summary, .extraction: [.instruction, .history]
        }
    }
}

/// Global is relative to a single host database. Home never grants a scope.
public enum ContextScope: Hashable, Codable, Sendable {
    case global, area(UUID), project(UUID), chat(UUID)
}

public struct SourceLocation: Codable, Hashable, Sendable {
    public let id: UUID
    public let version: Int
    public let position: String
    public let workspaceSource: WorkspaceSource?

    fileprivate init(workspace source: WorkspaceSource) {
        id = source.id
        version = source.version
        position = "workspace"
        workspaceSource = source
    }

    public init(_ id: UUID, version: Int = 1, position: String = "") {
        self.id = id
        self.version = version
        self.position = position
        workspaceSource = nil
    }
}

extension WorkspaceSource {
    public var location: SourceLocation { SourceLocation(workspace: self) }
}

/// Only these fields may be serialized as an additional model block.
public struct ContextBlock: Codable, Sendable, Equatable {
    /// A host-issued token is distinct from the untrusted display string.
    /// These fields carry no authority and are omitted for ordinary blocks.
    package struct Offer: Codable, Sendable, Equatable {
        package let handle: String
        package let name: String
        package let op: String

        package init(_ handle: String, _ name: String, op: String) {
            self.handle = handle
            self.name = name
            self.op = op
        }
    }

    public let kind: ContextKind
    public let citation: String
    public let label: String
    private let body: String
    package var offers: [Offer]?

    private enum CodingKeys: String, CodingKey { case kind, citation, label, body = "text", offers }

    /// Retain the human-readable catalog for in-process consumers. The
    /// model sees each offer exactly once, through the JSON encoder above.
    public var text: String {
        guard let offers else { return body }
        return (offers.map { $0.handle + " " + $0.name } + [body]).joined(separator:"\n")
    }

    public init(_ kind: ContextKind, citation: String, label: String, text: String) {
        self.kind = kind
        self.citation = citation
        self.label = label
        self.body = text
    }
}

public struct ContextCitation: Codable, Identifiable, Sendable {
    public let id: String
    public let kind: ContextKind
    public let location: SourceLocation
    public let label: String
    public init(id: String, kind: ContextKind, location: SourceLocation, label: String) {
        self.id = id
        self.kind = kind
        self.location = location
        self.label = label
    }
}

public struct ContextTrace: Codable, Sendable {
    package var preferredNameRevision: Int?
    public var candidateCount: Int?
    public var firstTextMilliseconds: Int?
    public var attachmentLabels: [String]?
    public var sources: [ContextCitation] = []
    public var omissions: [String] = []
    public var localReplayRevision: Int?
    /// Server-only direct parent Run IDs and fingerprints. Never a citation
    /// or a grant for another purpose. Absent on standing-only and old rows.
    package var localHistory: [UUID: String]?
    /// Exact set of directly used persistent facts, private to the server.
    /// A partial trace cannot silently become a standing-only replay.
    package var localMemory: Set<UUID>?
    public var completedAtRevision: Int?
    public var calls = 0
    public var inputTokens = 0
    public var estimatedBytes = 0
    public var restricted = false
    public var approved = false
    public init() {}
}
