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

struct WorkspaceCandidate: Sendable {
    let source: WorkspaceSource
    let title: String
    let excerpt: String
    var score: Int = 0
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

    func includes(_ kind: WorkspaceSourceKind, area: UUID?) -> Bool {
        (self.kind == nil || self.kind == kind) && (self.area == nil || self.area == area)
    }
}

enum WorkspaceAdapters {
    static let all: [any WorkspaceSearchAdapter] = [
        MemoryWorkspaceAdapter(),
        RecordWorkspaceAdapter()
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

    private static func name(_ adapter: any WorkspaceSearchAdapter) -> String {
        adapter.kinds.map(\.rawValue).sorted().joined(separator: "/")
    }

    init(in state: ServerState) throws {
        var entries: [String: [String: String]] = [:]
        for adapter in WorkspaceAdapters.all {
            entries[Self.name(adapter)] = try adapter.freeze(in: state)
        }
        grants = entries
    }

    func frozen(for adapter: any WorkspaceSearchAdapter) -> [String: String]? {
        grants[Self.name(adapter)]
    }
}
