import AidesCore
import Foundation

/// Only host code can supply a caller. There is no client-decodable option for
/// running as a model, a component, a background rule, or another device.
enum WorkspaceCaller: Sendable {
    case page(device: UUID, draft: OptionsRequest)
    case run(ContextRequest)
    // Host-side disambiguation only. Never a model lookup or a content read.
    case handoff(ContextRequest)
}

protocol WorkspaceSearchAdapter: Sendable {
    var kinds: Set<WorkspaceSourceKind> { get }
    func search(_ query: String, access: WorkspaceReadAccess) async throws -> WorkspaceCandidates
    func read(_ source: WorkspaceSource, access: WorkspaceReadAccess) async throws -> String
    func validate(_ source: WorkspaceSource, in state: ServerState) throws
    func freeze(in state: ServerState) throws -> [String: String]
    func allows(_ source: WorkspaceSource, frozen: [String: String], in state: ServerState) -> Bool
}

/// Keep the original byte representation for issued fingerprints, model
/// evidence and matching. Only the authenticated page sees separate lines.
/// Never infer field boundaries from punctuation in user or service text.
struct WorkspaceSearchFields: Sendable {
    let canonical: String
    let lines: String

    init(_ values: [String]) {
        canonical = values.joined(separator: " · ")
        lines = values.joined(separator: "\n")
    }

    init(verbatim text: String) {
        canonical = text
        lines = text
    }
}

struct WorkspaceCandidate: Sendable {
    let source: WorkspaceSource
    let title: String
    let fields: WorkspaceSearchFields
    var score: Int = 0
    var excerpt: String { fields.canonical }
    var pageExcerpt: String { fields.lines }
}

extension WorkspaceCandidate {
    init(source: WorkspaceSource, title: String, excerpt: String, score: Int = 0) {
        self.init(source: source, title: title, fields: .init(verbatim: excerpt), score: score)
    }

    func preview(forPage: Bool) throws -> String {
        func content(_ value: String) -> String {
            [title, value].filter { !$0.isEmpty }.joined(separator: "\n")
        }
        let original = content(excerpt)
        guard forPage, pageExcerpt != excerpt else { return original }
        // The gateway will check the displayed text too.
        try CloudBoundary.validate(original, local: true)
        return content(pageExcerpt)
    }
}

struct WorkspaceCandidates: Sendable {
    var hits: [WorkspaceCandidate] = []
    var issues: [WorkspaceSearchIssue] = []
}

struct WorkspaceReadAccess: Sendable {
    let state: ServerState
    let gateway: OperationGateway
    let host: Host?
    let store: StateStore<ServerState>?
    let scope: ResolvedScope
    let device: UUID
    let request: ContextRequest?
    let local: Bool
    let area: UUID?
    let kind: WorkspaceSourceKind?
    let frozen: [String: String]?
    var handoff = false

    func includes(_ kind: WorkspaceSourceKind, area: UUID?) -> Bool {
        (self.kind == nil || self.kind == kind) && (self.area == nil || self.area == area)
    }
}

enum WorkspaceAdapters {
    static let all: [any WorkspaceSearchAdapter] = [
        MemoryWorkspaceAdapter(),
        RecordWorkspaceAdapter(),
        DocumentWorkspaceAdapter(),
        ExternalWorkspaceAdapter()
    ]

    static func adapter(for source: WorkspaceSource) throws -> any WorkspaceSearchAdapter {
        guard let adapter = all.first(where: { $0.kinds.contains(source.kind) }) else {
            throw StorageError("The workspace source is unavailable.")
        }
        return adapter
    }
}

/// Stable names prevent a newly installed adapter from acquiring access to an
/// older turn. Freeze only identifiers and commitments, never response bodies.
struct WorkspaceReadBasis: Codable, Sendable {
    private let grants: [String: [String: String]]
    private var searchable: Bool?
    var hasSearchTargets: Bool { searchable == true }

    private static func name(_ adapter: any WorkspaceSearchAdapter) -> String {
        adapter.kinds.map(\.rawValue).sorted().joined(separator: "/")
    }

    init(in state: ServerState, scope: ResolvedScope? = nil, local: Bool = true, cloudLookup: Bool = false,
         recall: Bool = true, selectedKinds: Set<WorkspaceSourceKind>? = nil, automaticDocuments: Bool = true) throws {
        var entries: [String: [String: String]] = [:]
        for adapter in WorkspaceAdapters.all {
            if let selectedKinds, adapter.kinds.isDisjoint(with: selectedKinds) { continue }
            if !recall && (adapter.kinds.contains(.memory) || adapter.kinds.contains(.message)) { continue }
            var frozen = !automaticDocuments && adapter is DocumentWorkspaceAdapter
                ? WorkspaceFileGrant.frozen(in:state) : try adapter.freeze(in: state)
            if selectedKinds == nil, adapter.kinds.contains(.message), state.disabledMemory?.isEmpty == false {
                for chat in state.app.chats where frozen["chat/\(chat.id)"] != nil {
                    guard let owner = try? state.resolve(chat),
                          owner.path.allSatisfy({ state.disabledMemory?.contains($0) != true }) else {
                        frozen["chat/\(chat.id)"] = nil
                        continue
                    }
                }
            }
            entries[Self.name(adapter)] = frozen
        }
        grants = entries
        // An explicit selection or owner handoff may need frozen references
        // even though the model cannot discover additional sources.
        guard selectedKinds == nil, local || cloudLookup else { return }
        // A capability hint only. Never expose a new planner tool merely
        // because a cutoff or the current conversation was recorded.
        let business = entries.values.contains { items in
            items.keys.contains { key in
                key != "cutoff" && !key.hasPrefix("chat/") && !key.hasPrefix("note/") && !key.hasPrefix("run/")
            }
        }
        // Local turns already have their path's notes in TurnCatalog. For
        // cloud turns that catalog contains only explicitly selected notes.
        // Offer lookup for eligible ordinary facts on either side of the
        // area boundary, without adding them to the default model context.
        let memory = entries[Self.name(MemoryWorkspaceAdapter())]
        let searchableNote = state.context.notes.contains { id, note in
            guard id == note.id, memory?["note/\(id)"] != nil,
                  note.availableForRead(through: state.app.revision) else { return false }
            if local { return scope?.path.contains(note.scope) != true && note.modelContentLevel != .credential }
            return note.eligible && note.source == nil && note.modelContentLevel == .ordinary
        }
        let otherChats = recall && state.runs.contains { run in
            run.chatID != scope?.chatID && run.status == .completed && memory?["chat/\(run.chatID)"] != nil &&
            state.includesOriginal(run.inputMessageID, through:state.app.revision) &&
            state.context.traces[run.id]?.restricted == false
        }
        searchable = business || searchableNote || otherChats
    }

    func frozen(for adapter: any WorkspaceSearchAdapter) -> [String: String]? {
        grants[Self.name(adapter)]
    }
}
