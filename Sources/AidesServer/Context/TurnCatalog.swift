import AidesCore
import Foundation
import Vapor

struct TurnCatalog: Sendable {
    struct Skill: Sendable {
        let binding: ComponentBinding
        let package: InstalledComponent
        let entry: ComponentEntry
        let handle: String
    }
    struct Resource: Sendable {
        let binding: ComponentBinding
        let document: LibraryDocument
        let handle: String
    }
    /// nil means discovery. A dispatch check or citation resolves only its own
    /// metadata, including the connectors required by its selected methods.
    struct Filter {
        var documents = Set<UUID>()
        var skills = Set<UUID>()
        var notes: Set<UUID>? = []

        init(_ uses: Set<SourceUse>) {
            for use in uses {
                switch use {
                case .document(let id, _, _): documents.insert(id)
                case .skill(let id, _, _): skills.insert(id)
                case .note(let id, _): notes?.insert(id)
                case .memoryAvailable: notes = nil
                default: break
                }
            }
        }

        mutating func include(_ selection: TurnSelection?) {
            if let skill = selection?.skill { skills.insert(skill) }
            documents.formUnion(selection?.documents ?? [])
        }
    }

    let scope: ResolvedScope
    let registry: ComponentRegistry
    let skills: [Skill]
    let resources: [Resource]
    let notes: [ContextNote]
    let excludedRequirements: Bool

    init(state: ServerState, scope: ResolvedScope, registry: ComponentRegistry,
         selection: TurnSelection? = nil, local: Bool = true, browsing: Bool = false,
         basis: TaskBasis? = nil, requireSelections: Bool = true, checking: Filter? = nil) throws {
        self.scope = scope
        self.registry = registry
        let allowed = Set(selection?.approved ?? [])
        var filter = checking
        if requireSelections { filter?.include(selection) }
        let includeDocuments = scope.areaID != nil && filter?.documents.isEmpty != true
        let includeSkills = scope.areaID != nil && filter?.skills.isEmpty != true
        let documentsInScope = includeDocuments ? (state.documents ?? []).filter {
            filter?.documents.contains($0.id) != false
        } : []
        let byBinding = Dictionary(grouping: documentsInScope, by: \.binding)
        let bindings = (includeSkills || includeDocuments ? state.bindings ?? [] : []).filter { binding in
            guard binding.enabled, binding.area == scope.areaID,
                  binding.projects.isEmpty || binding.projects.contains(where: { $0 == scope.projectID }) else { return false }
            switch binding.kind {
            case .skill: guard filter?.skills.contains(binding.id) != false else { return false }
            case .connector: guard includeSkills || byBinding[binding.id] != nil else { return false }
            default: return false
            }
            guard let package = state.installed?[binding.component] else { return false }
            return basis?.allows(binding, package: package) != false
        }
        var methods = [Skill]()
        var documents = [Resource]()
        for binding in bindings {
            guard let package = state.installed?[binding.component],
                  let (_, entry) = package.manifest.entries.first(where: { $0.0 == binding.kind && $0.1.id == binding.entry }) else { continue }
            if binding.kind == .connector {
                for doc in byBinding[binding.id] ?? [] {
                    guard basis?.allows(doc) != false, local || (binding.eligible && allowed.contains(doc.id)) else { continue }
                    documents.append(Resource(binding: binding, document: doc, handle: "r\(documents.count + 1)"))
                }
            } else if binding.kind == .skill {
                guard browsing || !binding.manual || selection?.skill == binding.id,
                      local || (binding.eligible && allowed.contains(binding.id)) else { continue }
                let deps = (entry.requires ?? []).allSatisfy { dep in
                    bindings.contains { $0.component == binding.component && $0.kind == .connector && "connector:" + $0.entry == dep }
                }
                if !deps { continue }
                methods.append(Skill(binding: binding, package: package, entry: entry, handle: "s\(methods.count + 1)"))
            }
        }
        if requireSelections, let skill = selection?.skill, !methods.contains(where: { $0.binding.id == skill }) {
            throw StorageError("Selected skill is unavailable. Check dependencies and authorization.")
        }
        guard !requireSelections || Set(selection?.documents ?? []).isSubset(of: Set(documents.map { $0.document.id })) else {
            throw StorageError("Selected material is unavailable or has not been approved.")
        }
        skills = methods
        resources = documents
        let candidates = filter?.notes?.compactMap { state.context.notes[$0] } ?? Array(state.context.notes.values)
        let visible = candidates.filter {
            scope.path.contains($0.scope) && $0.status == .confirmed && ($0.expires ?? .distantFuture) > Date()
        }
        excludedRequirements = !local && visible.contains { $0.type == .instruction && (!$0.eligible || !allowed.contains($0.id)) }
        notes = visible.filter {
            basis?.allows($0) != false && (local || ($0.eligible && allowed.contains($0.id)))
        }.sorted { $0.updated > $1.updated }
    }

    func resource(_ id: UUID, version: Int) throws -> Resource {
        guard let entry = resources.first(where: { $0.document.id == id && $0.document.version == version }) else {
            throw StorageError("The document or its binding changed. Review the selection again.")
        }
        return entry
    }

    func skill(_ id: UUID, version: Int) throws -> Skill {
        guard let entry = skills.first(where: { $0.binding.id == id && $0.binding.version == version }) else {
            throw StorageError("The skill or its binding changed. Review the selection again.")
        }
        return entry
    }

    func options() -> [TurnOption] {
        var options = notes.map { TurnOption($0.id, $0.type == .instruction ? .instruction : .memory,
            $0.topic, "", eligible: $0.eligible) }
        for item in skills {
            options.append(TurnOption(item.binding.id, .skill, item.entry.name,
                item.entry.description ?? "", eligible: item.binding.eligible))
        }
        for resource in resources {
            options.append(TurnOption(resource.document.id, .reference, resource.document.name, "", eligible: resource.binding.eligible))
        }
        return options
    }

    func preview(_ id: UUID) throws -> String {
        if let note = notes.first(where: { $0.id == id }) { return note.value }
        if let item = skills.first(where: { $0.binding.id == id }) {
            let text = try registry.read(item.package, path: item.entry.entry)
            return item.entry.searchable + "\n" + String(decoding: text, as: UTF8.self)
        }
        if let resource = resources.first(where: { $0.document.id == id }) {
            return try registry.passages(resource.document).map { $0.location.position + "\n" + $0.text }.joined(separator: "\n")
        }
        throw Abort(.notFound)
    }
}

extension ServerState {
    func validateSelection(_ selection: TurnSelection, chat: Chat, model: ModelProfile) throws {
        let connection = app.cloudConnection(for: model)
        guard selection.revision == contextRevision, selection.documents.count <= 8,
              selection.approved.count <= 64, selection.modelID == model.id,
              selection.connectionID == connection?.id, selection.credentialRevision == connection?.credentialRevision
        else { throw Abort(.conflict, reason: "Context changed. Review this selection again.") }
        if let id = selection.reference {
            guard model.kind.isLocal, app.chats.contains(where: { source in
                source.archivedAt == nil && source.messages.contains { $0.id == id && $0.role != .system && context.traces[id]?.restricted != true }
            }) else { throw Abort(.forbidden, reason: "Message references require a local model.") }
        }
    }
}

/// Resolve exactly the source attached to a persisted citation. Revocation of
/// one citation must not authorize another, or invalidate unrelated evidence.
enum CitationTarget {
    case text(String)
    case document(TurnCatalog.Resource, SourceLocation)
    case method(TurnCatalog.Skill, String?, Bool)

    func read(using registry: ComponentRegistry) throws -> String {
        switch self {
        case let .text(text): text
        case let .document(doc, location): try doc.evidence(at: location, using: registry)
        case let .method(skill, name, local): try skill.read(using: registry, supplement: name, local: local)
        }
    }
}

extension ServerState {
    func citation(_ task: UUID, key: String, registry: ComponentRegistry) throws -> CitationTarget {
        let invalid = StorageError("This source is no longer available.")
        guard let source = context.traces[task]?.sources.first(where: { $0.id == key }),
              let pin = context.requests[task], pin.taskID == task,
              let work = app.tasks.first(where: { $0.id == task && $0.status == .completed }),
              let chat = app.chats.first(where: { $0.id == pin.scope.chatID && $0.archivedAt == nil }),
              let index = chat.messages.firstIndex(where: { $0.id == pin.origin }),
              let provider = pin.basis?.target.provider ?? app.models.first(where: { $0.id == pin.modelID })?.kind,
              pin.accepts(try resolve(chat)) else { throw invalid }
        try requirePairedDevice(pin.deviceID)
        let location = source.location
        let local = provider.isLocal
        var filter = TurnCatalog.Filter([])
        switch source.kind {
        case .memory, .instruction: filter.notes?.insert(location.id)
        case .skill: filter.skills.insert(location.id)
        case .reference:
            filter.documents.insert(location.id)
            filter.skills.insert(location.id)
        default: break
        }
        let catalog = try TurnCatalog(state: self, scope: pin.scope, registry: registry, selection: pin.selection,
                                      local: local, basis: pin.basis, requireSelections: false, checking: filter)
        switch source.kind {
        case .instruction, .memory:
            guard let note = catalog.notes.first(where: { $0.id == location.id && $0.version == location.version }),
                  (note.type == .instruction) == (source.kind == .instruction) else { throw invalid }
            return .text(note.value)
        case .skill:
            return .method(try catalog.skill(location.id, version: location.version), nil, local)
        case .reference:
            if pin.selection?.reference == location.id, let reference = try selectedReference(pin, local: local) {
                return .text(reference.text)
            }
            if local, let method = catalog.skills.first(where: { $0.binding.id == location.id }),
               method.binding.version == location.version, method.supplementNames.contains(location.position) {
                return .method(method, location.position, true)
            }
            return .document(try catalog.resource(location.id, version: location.version), location)
        case .history:
            let history = ChatHistory(self, chat: chat, before: index, work: work, local: local)
            guard context.forgotten[location.id] == nil,
                  let message = (history.earlier + history.recent).first(where: { $0.id == location.id }) else { throw invalid }
            return .text(message.text)
        default: throw invalid
        }
    }
}

func registerTurnRoutes(_ api: RoutesBuilder, service: AidesService) {
    let registry = ComponentRegistry(workspace: service.host.directory)
    api.post("context", "options") { request in
        let device = try await service.authenticatedDevice(request)
        let state = await service.store.snapshot()
        try state.requirePairedDevice(device)
        let draft = try decode(OptionsRequest.self, request)
        let chat = state.app.chats.first(where: { $0.id == draft.id }) ??
            Chat(title: "", role: .task, projectID: draft.project, areaID: draft.area, id: draft.id)
        let scope = try state.resolve(chat)
        let catalog = try TurnCatalog(state: state, scope: scope, registry: registry, browsing: true)
        return try json(ContextOptions(revision: scope.revision, items: catalog.options()))
    }
    api.post("context", "preview", ":id", ":revision") { request in
        let device = try await service.authenticatedDevice(request)
        let state = await service.store.snapshot()
        try state.requirePairedDevice(device)
        let draft = try decode(OptionsRequest.self, request)
        let chat = state.app.chats.first(where: { $0.id == draft.id }) ??
            Chat(title: "", role: .task, projectID: draft.project, areaID: draft.area, id: draft.id)
        let scope = try state.resolve(chat)
        guard request.parameters.get("revision") == String(scope.revision) else {
            throw Abort(.conflict, reason: "Context changed. Reload and retry.")
        }
        let key = try id(request)
        var filter = TurnCatalog.Filter([])
        filter.notes?.insert(key)
        filter.documents.insert(key)
        filter.skills.insert(key)
        let catalog = try TurnCatalog(state: state, scope: scope, registry: registry, browsing: true, checking: filter)
        let text = try catalog.preview(key)
        let latest = await service.store.snapshot()
        try latest.requirePairedDevice(device)
        let active = latest.app.chats.first(where: { $0.id == draft.id })
        let persisted = state.app.chats.contains { $0.id == draft.id }
        guard !persisted || active != nil, try latest.resolve(active ?? chat) == scope,
              try TurnCatalog(state: latest, scope: scope, registry: registry, browsing: true, checking: filter)
                .options().contains(where: { $0.id == key }) else {
            throw Abort(.conflict, reason: "Context changed. Reload and retry.")
        }
        return try json(ContextEvidence(text))
    }
    api.get("context", "source", ":id", ":key") { request in
        let device = try await service.authenticatedDevice(request)
        let state = await service.store.snapshot()
        try state.requirePairedDevice(device)
        let task = try id(request)
        guard let key = request.parameters.get("key") else { throw Abort(.notFound) }
        do {
            let source = try state.citation(task, key: key, registry: registry)
            let text = try source.read(using: registry)
            let latest = await service.store.snapshot()
            try latest.requirePairedDevice(device)
            _ = try latest.citation(task, key: key, registry: registry)
            return try json(ContextEvidence(text))
        } catch {
            throw Abort(.notFound, reason: "This source is no longer available.")
        }
    }
    api.get("context", "trace", ":id") { request in
        let device = try await service.authenticatedDevice(request)
        let state = await service.store.snapshot()
        try state.requirePairedDevice(device)
        return try json(state.context.traces[try id(request)] ?? ContextTrace())
    }
}
