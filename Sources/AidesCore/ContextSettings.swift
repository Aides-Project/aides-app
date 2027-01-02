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
    /// Existing records can refer to a message. Settings create standalone notes.
    public package(set) var source: UUID?
    public var automatic = false
    public var eligible = false
    public var version = 0
    package var generation: UUID? = UUID()
    public var revision = 0
    public var updated = Date()
    public var expires: Date?
    public var replaces: UUID?

    public init(scope: ContextScope, type: NoteType = .fact, topic: String = "", value: String) {
        id = UUID()
        self.scope = scope
        self.type = type
        self.topic = topic
        self.value = value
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

    // A synthesized enum decoder sees only recognized cases. Reject an edit
    // containing both an unknown action and a known one before applying either.
    private struct ActionKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let actions = try values.nestedContainer(keyedBy: ActionKey.self, forKey: .change)
        guard actions.allKeys.count == 1 else {
            throw DecodingError.dataCorruptedError(forKey: .change, in: values,
                debugDescription: "Expected exactly one memory change.")
        }
        revision = try values.decode(Int.self, forKey: .revision)
        change = try values.decode(MemoryChange.self, forKey: .change)
    }
}

/// A purpose-limited choice for the next user message. This carries no
/// permission to fetch the source or send it to a model.
public struct CanvasSummarySelection: Codable, Sendable, Equatable {
    public let documentID: UUID
    public let version: Int
    public let bindingID: UUID
    public var allowExport: Bool

    public init(documentID: UUID, version: Int, bindingID: UUID, allowExport: Bool = false) {
        self.documentID = documentID
        self.version = version
        self.bindingID = bindingID
        self.allowExport = allowExport
    }
}

/// A request for the owner Area to review a change, never an execution
/// approval. Send only to the dedicated versioned change endpoint.
package enum AreaChange: Codable, Equatable, Sendable {
    case shiftEvent(minutes: Int)
    case markRead
    case pauseRule
    case rename(name: String)
}

public struct TurnSelection: Codable, Sendable {
    public var revision: Int
    /// Optional per-task allowance for a v4 ordinary or continuing team turn.
    /// Reserve a complete model window before dispatch, then settle known usage.
    /// A missing value preserves the encoded selection and has no token ceiling.
    package var executionTokenLimit: Int?
    public var skill: UUID?
    public var reference: UUID?
    public var workspaceSources: [WorkspaceSource]?
    /// Explicit, complete interval. Never infer it from normal individual picks.
    package var reviewedInterval: ReviewedInterval?
    public var handoffChatID: UUID?
    package var areaChange: AreaChange?
    public var record: UUID?
    public var approveRecord: Bool?
    public var canvasSummary: CanvasSummarySelection?
    public var canvasRevision: CanvasRevisionSelection?
    /// Host-built report controls can use this one CSV only. Unlike canvasSummary,
    /// the document itself is also selected for the ordinary local reply.
    public var reportCanvas: CanvasSummarySelection?
    /// Display a widget in this answer. This binding is *not* a model source.
    public var analysisConnector: UUID?
    /// Ordered document IDs also bind the one-turn delegation to the exact
    /// selection. Changing any reference requires a new explicit choice.
    public var analysisDocuments: [UUID]?
    public var documents: [UUID] = []
    public var approved: [UUID] = []
    package var chatBrowse: ChatBrowseGrant?
    package var agentTools: AgentToolGrant?
    public var lookup = false
    /// A separate, one-turn grant for additional read-only requests to this
    /// same model. Lookup consent alone never opts a cloud recipient in.
    public var subagents: Bool?
    package var delivery: ComparisonDelivery?
    package var sharedSubagentInput: SharedSubagentInput?
    /// Restrict evidence to this submission's selected copies and files.
    /// An absent value preserves existing requests and their encoded digests.
    public var selectedOnly: Bool?
    /// Restrict this submission to its text and host rules. Older hosts
    /// cannot accept the dedicated route used when this flag is true.
    public var messageOnly: Bool?
    package var preferredName: PreferredNameUse?
    public var approvePreference: Bool?
    public var preferenceRevision: Int?
    public var modelID: UUID?
    public var connectionID: UUID?
    public var credentialRevision: Int?
    public init(revision: Int) { self.revision = revision }
}

extension TurnSelection {
    package var permitsAgentTools: Bool {
        agentTools?.validToolVersion != false && messageOnly != true && preferredName == nil && noOtherSources
    }

    public var compatibleWithMessageOnly: Bool { preferredName == nil && agentTools == nil && noOtherSources }
    package var compatibleWithPreferredName: Bool {
        preferredName != nil && messageOnly != true && agentTools == nil && noOtherSources
    }
    package var limitedToMessage: Bool { messageOnly == true || preferredName != nil }

    private var noOtherSources: Bool {
        chatBrowse == nil && delivery == nil && sharedSubagentInput == nil && !lookup && subagents != true && approved.isEmpty && documents.isEmpty && selectedOnly != true &&
            approvePreference != true && skill == nil && reference == nil && workspaceSources == nil && reviewedInterval == nil &&
            areaChange == nil && handoffChatID == nil && record == nil && approveRecord != true && canvasSummary == nil &&
            canvasRevision == nil && reportCanvas == nil && analysisConnector == nil && analysisDocuments == nil
    }

    public var compatibleWithSelectedOnly: Bool {
        chatBrowse == nil && agentTools == nil && !limitedToMessage && subagents != true && reference == nil && record == nil && approveRecord != true && areaChange == nil && handoffChatID == nil &&
            analysisDocuments == nil && analysisConnector == nil && canvasRevision == nil &&
            canvasSummary == nil && reportCanvas == nil &&
            (workspaceSources ?? []).allSatisfy { $0.kind == .document || $0.kind == .file }
    }

    /// Eligibility only. The host separately pins the route and the grant
    /// version, and checks the actual materials on every dispatch.
    public func permitsSubagents(local: Bool) -> Bool {
        chatBrowse == nil && agentTools == nil && (local || lookup) && !limitedToMessage && selectedOnly != true &&
            analysisDocuments == nil && analysisConnector == nil && canvasRevision == nil &&
            canvasSummary == nil && reportCanvas == nil && workspaceSources == nil &&
            reviewedInterval == nil && reference == nil && areaChange == nil && handoffChatID == nil &&
            record == nil && approveRecord != true
    }

    public func hasSelectedMaterial(attachments: Bool) -> Bool {
        attachments || !documents.isEmpty || workspaceSources?.contains { $0.kind == .document || $0.kind == .file } == true
    }

    public func acceptsReport(local: Bool) -> Bool {
        guard reportCanvas != nil || analysisConnector != nil else { return true }
        guard local, !lookup, !documents.isEmpty || analysisConnector != nil,
              documents.count <= 2, Set(documents).count == documents.count,
              approved.count == documents.count, Set(approved) == Set(documents),
              canvasRevision == nil, canvasSummary == nil, reference == nil,
              workspaceSources == nil, areaChange == nil, handoffChatID == nil, skill == nil,
              record == nil, approveRecord != true else { return false }
        if let analysisConnector, documents.contains(analysisConnector) { return false }
        guard let reportCanvas else { return true }
        return reportCanvas.version >= 0 && documents.contains(reportCanvas.documentID)
            && reportCanvas.bindingID != analysisConnector
    }

    public func permitsAnalysis(local: Bool) -> Bool {
        subagents != true && acceptsReport(local: local) && AnalysisWorkerProgress.supportedCounts.contains(documents.count) &&
            Set(documents).count == documents.count && approved.count == documents.count &&
            Set(approved) == Set(documents) && (local || lookup) &&
            canvasRevision == nil && canvasSummary == nil && reference == nil && workspaceSources == nil && areaChange == nil && handoffChatID == nil &&
            skill == nil && record == nil && approveRecord != true
    }

    public func acceptsAnalysis(local: Bool) -> Bool {
        analysisDocuments == nil || (analysisDocuments == documents && permitsAnalysis(local: local))
    }

    public var scopedCanvasSummary: CanvasSummarySelection? {
        guard analysisDocuments == nil, canvasRevision == nil, reportCanvas == nil, analysisConnector == nil,
              let choice = canvasSummary, choice.version >= 0,
              documents == [choice.documentID], approved == [choice.documentID],
              !lookup, reference == nil, workspaceSources == nil, areaChange == nil, handoffChatID == nil, skill == nil, record == nil, approveRecord != true else { return nil }
        return choice
    }
}

public struct TurnOption: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public let kind: ContextKind
    public let label: String
    public let preview: String
    public let eligible: Bool
    /// A page can offer a specific document revision for a single turn. A
    /// missing value on older hosts never confirms a versioned page request.
    public let version: Int?
    public let canvasBindingID: UUID?
    /// Display only, after catalog filtering. Never copied to TurnSelection.
    public let displayScope: ContextScope?
    public init(_ id: UUID, _ kind: ContextKind, _ label: String, _ preview: String, eligible: Bool,
                version: Int? = nil, canvasBindingID: UUID? = nil, displayScope: ContextScope? = nil) {
        self.displayScope = displayScope
        self.canvasBindingID = canvasBindingID
        self.id = id
        self.kind = kind
        self.label = label
        self.preview = preview
        self.eligible = eligible
        self.version = version
    }
}

public struct OptionsRequest: Codable, Sendable {
    package var reviewInterval: ReviewedInterval?
    public let id: UUID
    public let area: UUID?
    public let project: UUID?
    /// Used solely to label human-facing choices in the options response.
    public let locale: String?
    public init(_ chat: Chat, locale: String? = nil) {
        self.locale = locale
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
    /// Optional, display-only projection of the names already present in label.
    /// Do not parse aliases, compare names for authorization, or send these to a model.
    public struct Names: Codable, Sendable, Equatable {
        public let connection: String
        public let alias: String?
        public let source: String?
        public let duplicate: Bool

        public init(connection: String, alias: String? = nil, source: String? = nil, duplicate: Bool = false) {
            self.connection = connection
            self.alias = alias == connection ? nil : alias
            self.source = source
            self.duplicate = duplicate
        }

        public var title: String { alias.map { $0 + " (" + connection + ")" } ?? connection }

        public func label(for id: UUID) -> String {
            title + (duplicate ? " #" + String(id.uuidString.prefix(8)) : "")
        }
    }
    public let names: Names?

    public init(id: UUID, workspace: UUID, connection: UUID, label: String, status: AccountConnectionStatus,
                credentialIssue: AccountCredentialIssue? = nil, names: Names? = nil) {
        self.id = id
        self.workspace = workspace
        self.connection = connection
        self.label = label
        self.status = status
        self.credentialIssue = credentialIssue
        self.names = names
    }
}

public struct ContextOptions: Codable, Sendable {
    public let revision: Int
    public let items: [TurnOption]
    public let unavailableAccounts: [AccountAccessIssue]?
    public let supportsDocumentAnalysis: Bool?
    /// A missing limit on a supporting host means the original fixed pair.
    public let analysisWorkerLimit: Int?
    /// A missing or unknown version must never enable the cloud control.
    public var subagentVersion: Int?
    package var comparisonVersion: Int?
    package var sharedSubagentVersion: Int?
    package var supportsSeparateChecks: Bool?
    package var chatBrowse: AgentToolOffer?
    package var agentTools: AgentToolOffer?
    package var agentTerminalVersion: Int?
    package var areaChangeVersion: Int?
    public let supportsWorkspaceSearch: Bool?
    public let supportsSelectedOnly: Bool?
    public let supportsMessageOnly: Bool?
    package var supportsPreferredName: Bool?
    package var supportsReviewedInterval: Bool?
    package var supportsShortInterval: Bool?
    package var supportsConfirmedStart: Bool?
    package var intervalSources: [WorkspaceSource]?
    public let supportsReportCanvas: Bool?
    /// Distinct from agent tools, even if one connector supports both uses.
    public let analysisWidgets: [TurnOption]?
    public init(revision: Int, items: [TurnOption], unavailableAccounts: [AccountAccessIssue]? = nil,
                supportsDocumentAnalysis: Bool? = nil, supportsWorkspaceSearch: Bool? = nil,
                supportsReportCanvas: Bool? = nil, analysisWidgets: [TurnOption]? = nil,
                analysisWorkerLimit: Int? = nil, supportsSelectedOnly: Bool? = nil, supportsMessageOnly: Bool? = nil) {
        self.supportsSelectedOnly = supportsSelectedOnly
        self.supportsMessageOnly = supportsMessageOnly
        self.analysisWorkerLimit = analysisWorkerLimit
        self.supportsReportCanvas = supportsReportCanvas
        self.analysisWidgets = analysisWidgets
        self.supportsWorkspaceSearch = supportsWorkspaceSearch
        self.supportsDocumentAnalysis = supportsDocumentAnalysis
        self.unavailableAccounts = unavailableAccounts
        self.revision = revision
        self.items = items
    }

    package func supportsAnalysis(count: Int) -> Bool {
        guard supportsDocumentAnalysis == true, AnalysisWorkerProgress.supportedCounts.contains(count) else { return false }
        return analysisWorkerLimit.map { count <= $0 } ?? (count == 2)
    }
}

public struct ContextEvidence: Codable, Sendable {
    public let text: String
    public init(_ text: String) { self.text = text }
}
