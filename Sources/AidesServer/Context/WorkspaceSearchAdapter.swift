import AidesCore
import Foundation
import Vapor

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
    var research: HomeResearchReader?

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
    struct FileLocation: Codable, Sendable {
        let area: UUID
        let page: UUID
        let item: UUID
    }
    private(set) var fileLocation: FileLocation?

    /// A direct request to locate a file in a named area can use an
    /// existing host listing. Never fall back to another directory, to
    /// previews, or to a search across all workspace adapters.
    init?(locating name: String, question: String, in state: ServerState) throws {
        let direct = RecallPolicy.direct(question,preservingNames:true).trimmingCharacters(in:.whitespaces)
        guard let range = direct.range(of:name,options:.caseInsensitive) else { return nil }
        let before = direct[..<range.lowerBound].lowercased().trimmingCharacters(in:.whitespaces)
        let after = direct[range.upperBound...].lowercased().trimmingCharacters(in:.whitespaces.union(.punctuationCharacters))
        let areas = state.app.areas.filter { area in
            let title = area.name.lowercased()
            guard !title.isEmpty else { return false }
            return (before.wholeMatch(of: /(?:please )?(?:find|locate|search for)/) != nil && after == "in " + title) ||
                (after.isEmpty && ["查找","找","搜索"].contains(where: { before == "在" + title + $0 }))
        }
        if areas.isEmpty { return nil }
        let ambiguous = Abort(.conflict, reason:"Choose a single available file location and try again.")
        guard areas.count == 1, let area = areas.first, let workspace = state.workspaceID else { throw ambiguous }
        let roots = (state.bindings ?? []).compactMap { page -> WorkspaceFileGrant? in
            guard page.kind == .view, page.area == area.id, page.projects.isEmpty,
                  let grant = try? WorkspaceFileGrant(page:page.id,project:nil,provider:.host,in:state),
                  (try? grant.agentListing(in:state)) != nil else { return nil }
            return grant
        }
        guard roots.count == 1, let root = roots.first else { throw ambiguous }
        let item = try root.source(workspace:workspace,name:String(direct[range]),version:"").id
        fileLocation = FileLocation(area:area.id,page:root.page.id,item:item)
        grants = [Self.name(DocumentWorkspaceAdapter()):[root.page.id.uuidString:root.stamp]]
        searchable = true
    }

    var onlyNamedFile: Bool {
        guard let fileLocation, grants.count == 1, let grant = frozen(for:DocumentWorkspaceAdapter()) else { return false }
        return grant.count == 1 && grant[fileLocation.page.uuidString] != nil
    }

    private static func name(_ adapter: any WorkspaceSearchAdapter) -> String {
        adapter.kinds.map(\.rawValue).sorted().joined(separator: "/")
    }

    init(browse grant: ChatBrowseGrant, state: ServerState, revision: Int) throws {
        let adapter = MemoryWorkspaceAdapter()
        grants = [Self.name(adapter): try adapter.freezeBrowse(grant, in: state, revision: revision)]
    }

    /// No note catalog, chat-wide grant, or capability to search. A
    /// shorter or wider selection cannot reuse these signed originals.
    init(reviewedMessages sources: [WorkspaceSource], revision: Int) throws {
        guard !sources.isEmpty, Set(sources.map(\.id)).count == sources.count else {
            throw OperationGateway.Denied()
        }
        var selected = ["cutoff": String(revision)]
        for source in sources {
            guard source.kind == .message, !source.localOnly, !source.signature.isEmpty,
                  source.version <= revision else { throw OperationGateway.Denied() }
            selected[MemoryWorkspaceAdapter.selectedKey(source)] = try TaskBasis.fingerprint(source)
        }
        grants = [Self.name(MemoryWorkspaceAdapter()): selected]
    }

    /// Only the two reviewed locators. In particular there is no chat-wide
    /// grant, note catalog, or capability to discover another message.
    init(research sources: [WorkspaceSource], revision: Int) throws {
        guard sources.count == 2, sources[0].id != sources[1].id else { throw OperationGateway.Denied() }
        var selected = ["cutoff": String(revision)]
        for source in sources {
            guard source.kind == .message, source.position == MessageRole.user.rawValue,
                  !source.localOnly, !source.signature.isEmpty, source.version <= revision else {
                throw OperationGateway.Denied()
            }
            selected[MemoryWorkspaceAdapter.selectedKey(source)] = try TaskBasis.fingerprint(source)
        }
        grants = [Self.name(MemoryWorkspaceAdapter()): selected]
    }

    init(in state: ServerState, scope: ResolvedScope? = nil, local: Bool = true, cloudLookup: Bool = false,
         recall: Bool = true, selectedKinds: Set<WorkspaceSourceKind>? = nil,
         selectedSources: [WorkspaceSource] = [], automaticDocuments: Bool = true) throws {
        var entries: [String: [String: String]] = [:]
        for adapter in WorkspaceAdapters.all {
            if let selectedKinds, adapter.kinds.isDisjoint(with: selectedKinds) { continue }
            if !recall && (adapter.kinds.contains(.memory) || adapter.kinds.contains(.message)) { continue }
            var frozen = !automaticDocuments && adapter is DocumentWorkspaceAdapter
                ? WorkspaceFileGrant.frozen(in:state) : try adapter.freeze(in: state)
            if adapter.kinds.contains(.message) {
                for source in selectedSources where source.kind == .message && !source.signature.isEmpty {
                    frozen[MemoryWorkspaceAdapter.selectedKey(source)] = try TaskBasis.fingerprint(source)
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
