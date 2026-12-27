import AidesCore
import Foundation

/// An imported copy is identified by its collection and immutable version.
/// No original path or resource selector participates in a copy lookup.
private struct WorkspaceCopy {
    let workspace: UUID
    let document: LibraryDocument
    let binding: ComponentBinding
    let account: UUID?
    let stamp: String
    let reference: Bool
    let outbound: Bool

    var key: String { "copy/" + document.id.uuidString + "/" + binding.id.uuidString + "/" + stamp }

    static func authorized(in state: ServerState, area: UUID?, id: UUID? = nil,
                           reader: UUID? = nil) -> [WorkspaceCopy] {
        guard let workspace = state.workspaceID, let docs = state.documents, !docs.isEmpty else { return [] }
        let byID = Dictionary(grouping: id == nil ? docs : docs.filter { $0.id == id }, by: \.id)
        var result = [WorkspaceCopy]()
        for binding in state.bindings ?? [] where binding.kind == .connector &&
            (reader == nil || binding.id == reader) && (area == nil || binding.area == area) {
            guard binding.generation != nil, (try? state.activeBinding(binding.id)) != nil,
                  let package = state.installed?[binding.component], package.storageKey == binding.component,
                  let definition = package.definition(binding), let settings = state.components.settings[binding.id],
                  let slots = settings["slots"]?.objectValue, state.connectionEnabled(for: binding.id),
                  let grant = try? state.agentGrant(binding, settings),
                  let identity = try? TaskBasis.fingerprint(binding),
                  binding.projects.allSatisfy({ project in
                      state.app.projects.contains { $0.id == project && $0.areaID == binding.area }
                  }) else { continue }
            let epoch = state.componentEpoch(binding)?.uuidString ?? ""
            for slot in slots.keys.sorted() {
                guard let assignment = slots[slot],
                      let permissions = assignment["permissions"]?.strings,
                      permissions.contains("read"), permissions.contains("search"),
                      let set = try? state.checkSlot(assignment, key: slot, binding: binding, definition: definition),
                      set.id == assignment["dataset"]?.uuid, set.definition == ComponentDataset.documents,
                      set.copiesVerified != false, Set(set.documentIDs).count == set.documentIDs.count else { continue }
                for member in set.documentIDs where id == nil || member == id {
                    guard let versions = byID[member], versions.count == 1, let doc = versions.first,
                          doc.binding == set.id, doc.version >= 0, ResolvedLocationItem.leaf(doc.name),
                          let version = try? TaskBasis.fingerprint(doc),
                          let stamp = try? TaskBasis.fingerprint([workspace.uuidString, identity, version, slot,
                            grant, epoch, package.generation?.uuidString ?? "", package.digest ?? "",
                            String(set.revision)]) else { continue }
                    let canReference = permissions.contains("reference") && !binding.manual
                    result.append(WorkspaceCopy(workspace: workspace, document: doc, binding: binding,
                        account: settings["connection"]?.uuid, stamp: stamp, reference: canReference,
                        outbound: canReference && binding.eligible && permissions.contains("outbound")))
                }
            }
        }
        return result
    }

    func source(_ position: String, local: Bool) -> WorkspaceSource {
        WorkspaceSource(workspace: workspace, area: binding.area,
            project: binding.projects.count == 1 ? binding.projects.first : nil, kind: .document,
            id: document.id, version: document.version, position: position, fingerprint: stamp,
            binding: binding.id, generation: binding.generation, account: account, localOnly: local)
    }

    static func resolve(_ source: WorkspaceSource, in state: ServerState) throws -> Self {
        guard source.kind == .document, source.binding != nil, !source.position.isEmpty,
              let copy = authorized(in: state, area: source.area, id: source.id, reader: source.binding)
                .first(where: { $0.stamp == source.fingerprint }),
              source.unsigned == copy.source(source.position, local: source.localOnly),
              source.localOnly || copy.outbound else { throw ComponentAdapterError.denied }
        return copy
    }

    /// Check the whole immutable copy before ranking. A secret outside the
    /// matching slice must not enter a search index or a clipped excerpt.
    func verified(_ access: WorkspaceReadAccess) async throws -> (parts: [Passage], local: Bool) {
        guard access.request == nil || (reference && access.frozen?[key] == stamp),
              access.local || outbound else { throw ComponentAdapterError.denied }
        let state = await access.store?.snapshot() ?? access.state
        if let request = access.request { _ = try access.gateway.policy.scope(for: request, in: state) }
        else { _ = try access.gateway.policy.page(access.device, in: state) }
        _ = try Self.resolve(source("check", local: true), in: state)
        let parts = try access.gateway.workspacePassages(document, reader: binding.id, in: state)
        var level = CloudBoundary.classify(document.name, inherited: outbound ? .ordinary : .localOnly)
        if parts.contains(where: \.recognized) {
            guard access.local else { throw ComponentAdapterError.denied }
            level = max(level, .localOnly)
        }
        for part in parts {
            try Task.checkCancellation()
            level = CloudBoundary.classify(part.text, inherited: level)
            guard level != .credential, access.local || level == .ordinary else { throw ComponentAdapterError.denied }
        }
        return (parts, level != .ordinary)
    }
}

struct DocumentWorkspaceAdapter: WorkspaceSearchAdapter {
    let kinds: Set<WorkspaceSourceKind> = [.document, .file]

    func freeze(in state: ServerState) throws -> [String: String] {
        var grants = WorkspaceFileGrant.frozen(in: state)
        for copy in WorkspaceCopy.authorized(in: state, area: nil) where copy.reference {
            // A connector can have multiple document slots. Never combine
            // permissions from separate slots.
            grants[copy.key] = copy.stamp
        }
        return grants
    }

    func validate(_ source: WorkspaceSource, in state: ServerState) throws {
        switch source.kind {
        case .file: _ = try WorkspaceFileGrant.resolve(source, in: state)
        case .document: _ = try WorkspaceCopy.resolve(source, in: state)
        default: throw ComponentAdapterError.denied
        }
    }

    func allows(_ source: WorkspaceSource, frozen: [String: String], in state: ServerState) -> Bool {
        if source.kind == .file {
            guard let grant = try? WorkspaceFileGrant.resolve(source, in: state) else { return false }
            return grant.permitsAgent(frozen: frozen, in: state)
        }
        guard let copy = try? WorkspaceCopy.resolve(source, in: state), copy.reference else { return false }
        return frozen[copy.key] == copy.stamp
    }

    func search(_ query: String, access: WorkspaceReadAccess) async throws -> WorkspaceCandidates {
        var results = WorkspaceCandidates()
        if access.kind == nil || access.kind == .document {
            var seen = Set<UUID>()
            let copies = WorkspaceCopy.authorized(in: access.state, area: access.area)
            for copy in copies where !seen.contains(copy.document.id) {
                try Task.checkCancellation()
                do {
                    let content = try await copy.verified(access)
                    let search = LibrarySearch(query, in: content.parts)
                    for (index, match) in search.hits.enumerated() {
                        results.hits.append(WorkspaceCandidate(
                            source: copy.source(match.location.position, local: content.local),
                            title: match.name, excerpt: match.text, score: 3 - index))
                    }
                    seen.insert(copy.document.id)
                    if search.degraded {
                        results.issues.append(.init(kind: .document, reason: .partial, area: copy.binding.area))
                    }
                } catch is CancellationError { throw CancellationError() }
                catch {
                    let denied = (error as? ComponentAdapterError) == .denied
                    results.issues.append(.init(kind: .document, reason: denied ? .unauthorized : .unavailable,
                                                area: copy.binding.area))
                }
            }
        }
        if access.kind == nil || access.kind == .file {
            let files = try await WorkspaceOriginals.search(query, access: access)
            results.hits += files.hits
            results.issues += files.issues
        }
        return results
    }

    func read(_ source: WorkspaceSource, access: WorkspaceReadAccess) async throws -> String {
        if source.kind == .file { return try await WorkspaceOriginals.read(source, access: access) }
        let copy = try WorkspaceCopy.resolve(source, in: access.state)
        let content = try await copy.verified(access)
        guard source.localOnly == content.local,
              let match = content.parts.first(where: { $0.location.position == source.position })
        else { throw ComponentAdapterError.conflict }
        return match.text
    }
}
